// MCP contract v2 preset and local library tools (item 332, Phase A5):
//   - export_current_preset   (read, pedal required; refuses lossy unknowns, never queries off-FX)
//   - inspect_preset          (read, offline ok; enriched with pedal_check when connected)
//   - import_preset           (confirm, pedal required; unsaved live edits only, apply_expression defaults false,
//                              pins target BEFORE async lookup, never mutates shared cab slots, honest reporting)
//   - list_library_presets    (read, offline ok)
//   - get_library_preset      (read, offline ok)
//   - search_library_presets  (read, offline ok)
//   - save_preset_to_library  (live, offline ok for inline preset JSON; pedal required only for from_current: true)

import Foundation
import NanoCore

extension AgentBridge {
    // MARK: - export_current_preset

    func exportCurrentPresetTool(_ a: [String: JSONValue], load: Int) async throws -> (JSONValue, String) {
        // Pin sound + connection BEFORE any async lookup (never re-pin).
        try stillOn(load)
        let pinnedSound = store.currentSound
        let pinnedConn = store.firstRead.number

        await loadCabLevel()
        guard store.connected, store.firstRead.number == pinnedConn else {
            throw MCPRefusal("The connection to the pedal changed before export started.")
        }
        guard store.stillOn(pinnedSound), store.loads.load == load, !store.loads.loading else {
            throw MCPRefusal("The pedal switched to another preset before export started.")
        }

        let includeRaw = a["include_raw"]?.boolValue ?? true
        let includeExpression = a["include_expression"]?.boolValue ?? true
        let metaObj = a["meta"]?.objectValue
        let metaAuthor = metaObj?["author"]?.stringValue
        let metaDescription = metaObj?["description"]?.stringValue

        let payload: PresetExportPayload
        switch await store.buildCurrentPresetExportData(
            includeRaw: includeRaw,
            includeExpression: includeExpression,
            metaAuthor: metaAuthor,
            metaDescription: metaDescription,
            pinnedSound: pinnedSound,
            pinnedConnection: pinnedConn
        ) {
        case .failure(let err):
            throw MCPRefusal(err.message)
        case .success(let p):
            payload = p
        }

        let checked = NanoPresetChecker.shared.check(payload.data)
        guard checked.ok, let presetJSON = checked.data else {
            let detail = checked.errors.map { ($0.path.isEmpty ? "" : "\($0.path): ") + $0.message }.joined(separator: " ")
            throw MCPRefusal("Export validation failed: \(detail)")
        }

        let warnings = payload.warnings + checked.warnings.map { ($0.path.isEmpty ? "" : "\($0.path): ") + $0.message }
        let incomplete = presetJSON["preset"]?["incomplete"] ?? .array(["irPhase", "usbMidiOut"])
        let summary = "exported preset \(payload.presetNumber) “\(payload.presetName)”"
        let result: JSONValue = [
            "summary": .string(summary),
            "preset": presetJSON,
            "warnings": .array(warnings.map(JSONValue.string)),
            "unread_slots": .array(payload.unreadSlots.map { .string($0.rawValue) }),
            "incomplete": incomplete,
        ]
        return (result, summary)
    }

    // MARK: - inspect_preset

    func inspectPresetTool(_ a: [String: JSONValue]) async throws -> (JSONValue, String) {
        let hasPreset = a["preset"] != nil
        let hasID = a["library_id"] != nil
        if hasPreset == hasID {
            throw MCPRefusal(hasPreset ? "Give either preset or library_id, not both." : "Give either preset or library_id.")
        }

        let rawData: Data
        let sourceObj: JSONValue
        let label: String
        if let id = a["library_id"]?.stringValue {
            let record = try await readLibraryRecord(id: id)
            rawData = record.rawData
            sourceObj = record.preset
            label = "library preset “\(record.entry.name)”"
        } else {
            sourceObj = a["preset"]!
            rawData = Data(sourceObj.compact.utf8)
            label = "inline preset"
        }

        let checked = await Task.detached(priority: .userInitiated) {
            NanoPresetChecker.shared.check(rawData)
        }.value

        var findingsErrors = checked.errors
        if checked.ok && checked.kind != .preset {
            let msg = checked.kind == .backup
                ? "This is a whole-pedal backup file (nano-backup), not a single preset file (nano-preset)."
                : "This is not a single-preset (nano-preset) file."
            findingsErrors.append(PresetFormatFinding(code: "format.unknown", path: "format", message: msg))
        }

        if !findingsErrors.isEmpty || checked.data?["preset"] == nil {
            let errList = findingsErrors.map(Self.findingJSON)
            let warnList = checked.warnings.map(Self.findingJSON)
            let versionVal: JSONValue = sourceObj["formatVersion"]?.stringValue.map(JSONValue.string) ?? .null
            let line = "inspected \(label) (\(findingsErrors.count) error\(findingsErrors.count == 1 ? "" : "s"))"
            return ([
                "ok": false,
                "format_version": versionVal,
                "summary": .null,
                "errors": .array(errList),
                "warnings": .array(warnList),
                "pedal_check": .null,
            ], line)
        }

        let doc = checked.data!
        let p = doc["preset"]!
        let presetName = p["name"]?.stringValue ?? "Preset"

        func numVal(_ entry: JSONValue?, spec: NanoPresetChecker.ControlSpec) -> JSONValue {
            guard let entry else { return .null }
            if let v = entry["value"], v != .null { return v }
            if let raw = entry["raw"]?.numberValue {
                switch spec.shown(raw) {
                case .number(let n): return .number((n * 10).rounded() / 10)
                case .option(let s): return .string(s)
                case .unknown: return .null
                }
            }
            return .null
        }

        let gateRed = p["gate"]?["reduction"]
        let gatePct: JSONValue = {
            if let v = gateRed?["value"] {
                if v != .null { return v }
            }
            if let raw = gateRed?["raw"]?.intValue, (108...208).contains(raw) {
                return .number(Double(raw - 108))
            }
            return .null
        }()
        let gateRawJSON: JSONValue = gateRed?["raw"] ?? .null

        let fxSummary: [JSONValue] = Slot.allCases.compactMap { slot in
            guard let fx = p["effects"]?[slot.rawValue], fx != .null else { return nil }
            var item: [String: JSONValue] = [
                "slot": .string(slot.rawValue),
                "model": fx["model"] ?? .null,
                "on": .bool(fx["on"]?.boolValue == true),
                "unread": .bool(fx["unread"]?.boolValue == true),
            ]
            if let id = fx["id"], id != .null { item["id"] = id }
            return .object(item)
        }

        let sweepsCount = p["expression"]?["sweeps"]?.objectValue?.count ?? 0
        let switchesCount = p["expression"]?["switches"]?.objectValue?.count ?? 0
        let incompleteJSON = p["incomplete"] ?? .array([])

        let summaryObj: JSONValue = [
            "name": .string(presetName),
            "tempo_bpm": p["tempo"]?["value"] ?? .null,
            "amp": [
                "gain": numVal(p["amp"]?["gain"], spec: NanoPresetChecker.controlKnob),
                "bass": numVal(p["amp"]?["bass"], spec: NanoPresetChecker.controlKnob),
                "mid": numVal(p["amp"]?["mid"], spec: NanoPresetChecker.controlKnob),
                "treble": numVal(p["amp"]?["treble"], spec: NanoPresetChecker.controlKnob),
                "level": numVal(p["amp"]?["level"], spec: NanoPresetChecker.controlKnob),
                "volume_db": numVal(p["capture"]?["volume"], spec: NanoPresetChecker.controlVolume),
            ],
            "capture": [
                "on": .bool(p["capture"]?["on"]?.boolValue == true),
                "source": p["capture"]?["source"] ?? "unknown",
                "name": p["capture"]?["name"] ?? .null,
                "hash": p["capture"]?["hash"] ?? .null,
                "cloudId": p["capture"]?["cloudId"] ?? .null,
            ],
            "cab": [
                "on": .bool(p["cab"]?["on"]?.boolValue == true),
                "source": p["cab"]?["source"] ?? "unknown",
                "name": p["cab"]?["name"] ?? .null,
                "mic": p["cab"]?["mic"] ?? .null,
                "position": p["cab"]?["position"] ?? .null,
                "has_wav": .bool(p["cab"]?["wav"] != nil && p["cab"]?["wav"] != .null),
            ],
            "gate": [
                "on": .bool(p["gate"]?["on"]?.boolValue == true),
                "reduction_percent": gatePct,
                "raw": gateRawJSON,
            ],
            "effects": .array(fxSummary),
            "expression_count": .number(Double(sweepsCount + switchesCount)),
            "incomplete": incompleteJSON,
        ]

        var pedalCheck: JSONValue = .null
        if store.connected && store.state != nil && !store.loads.loading && store.firstReadRefusal == nil {
            let lib = await store.ensureLibrary()
            if store.connected && store.state != nil {
                let env = makeImportEnvironment(library: lib)
                if case .valid(let plan) = PresetImportPlanner.plan(checked: checked, environment: env) {
                    pedalCheck = buildPedalCheck(preset: p, plan: plan, library: lib)
                }
            }
        }

        let result: JSONValue = [
            "ok": true,
            "format_version": doc["formatVersion"] ?? .string(NanoPresetChecker.version),
            "summary": summaryObj,
            "errors": .array([]),
            "warnings": .array(checked.warnings.map(Self.findingJSON)),
            "pedal_check": pedalCheck,
        ]
        return (result, "inspected preset “\(presetName)”")
    }

    // MARK: - import_preset

    func importPresetTool(_ a: [String: JSONValue], client: String, load: Int) async throws -> (JSONValue, String) {
        let hasPreset = a["preset"] != nil
        let hasID = a["library_id"] != nil
        if hasPreset == hasID {
            throw MCPRefusal(hasPreset ? "Give either preset or library_id, not both." : "Give either preset or library_id.")
        }

        // Pin target identity & session generation BEFORE ANY async lookup (library load, format check,
        // pedal library read, or confirmation dialog) and NEVER re-pin!
        if let why = store.presetFileRefusal { throw MCPRefusal(why) }
        guard let target = await store.captureImportTarget() else {
            throw MCPRefusal(store.presetFileRefusal ?? errors.busy)
        }
        try stillOn(load)

        func assertPinned(_ phase: String) async throws {
            let sameConn = store.connected && store.session === target.session && store.firstRead.number == target.connection
            guard sameConn else {
                throw MCPRefusal("The connection to the pedal was lost \(phase), so nothing was sent.")
            }
            let sameGen = await target.session.currentPresetGeneration == target.generation
            guard store.stillOn(target.sound), store.loads.load == load, !store.loads.loading, sameGen else {
                throw MCPRefusal("The pedal switched to another preset \(phase), so nothing was sent.")
            }
        }

        let data: Data
        let label: String
        if let id = a["library_id"]?.stringValue {
            let record = try await readLibraryRecord(id: id)
            try await assertPinned("while loading the preset from the local library")
            data = record.rawData
            label = record.entry.name
        } else {
            data = Data(a["preset"]!.compact.utf8)
            label = a["preset"]?["preset"]?["name"]?.stringValue ?? "inline preset"
        }

        let precheck = await Task.detached(priority: .userInitiated) {
            NanoPresetChecker.shared.check(data)
        }.value
        try await assertPinned("while validating the preset")

        guard precheck.ok, precheck.kind == .preset else {
            let msg: String
            if !precheck.errors.isEmpty {
                msg = precheck.errors.map { ($0.path.isEmpty ? "" : "\($0.path): ") + $0.message }.joined(separator: " ")
            } else if precheck.kind == .backup {
                msg = "This is a whole-pedal backup file (nano-backup), not a single preset file (nano-preset)."
            } else {
                msg = "This is not a valid nano-preset file."
            }
            throw MCPRefusal("Preset validation failed: \(msg)")
        }

        await loadCabLevel()
        try await assertPinned("while reading cab settings")
        let lib = await store.ensureLibrary()
        try await assertPinned("while reading the pedal library")

        let missingCapture: PresetImportOptions.MissingReferencePolicy = a["missing_capture"]?.stringValue == "off" ? .bypass : .keep
        let missingCab: PresetImportOptions.MissingReferencePolicy = a["missing_cab"]?.stringValue == "off" ? .bypass : .keep
        let applyExpression = a["apply_expression"]?.boolValue ?? false   // default false (locked decision #4)
        let options = PresetImportOptions(
            missingCapture: missingCapture,
            missingCab: missingCab,
            applyExpression: applyExpression
        )

        let env = makeImportEnvironment(library: lib)
        let plan: PresetImportPlan
        switch PresetImportPlanner.plan(checked: precheck, environment: env, options: options) {
        case .invalid(let summary, _):
            throw MCPRefusal("Preset validation failed: \(summary)")
        case .valid(let p):
            plan = p
        }

        let presetNumber = target.sound.preset + 1
        var lines = buildImportDialogLines(plan: plan, presetNumber: presetNumber, options: options)
        if lines.isEmpty {
            lines.append("Nothing is saved on the pedal until you click Save.")
        }

        guard try await confirm(
            "import_preset",
            askedBy: client,
            title: "Apply “\(plan.presetName)” to preset \(presetNumber) as unsaved edits?",
            lines: lines,
            button: "Apply as live edits"
        ) else {
            throw MCPRefusal(errors.cancelled)
        }

        // Verify pinned target IMMEDIATELY after confirmation dialog — never write to a different preset!
        try await assertPinned("while the confirmation dialog was open")

        let report = await store.importPreset(
            data: data,
            fileName: label,
            target: target,
            options: options,
            showReportSheet: false
        )

        if report.status == .aborted || report.status == .failed {
            throw MCPRefusal(report.summary)
        }
        if report.appliedSteps == 0 && !report.failedSteps.isEmpty {
            throw MCPRefusal("Every preset write failed on the pedal (\(report.failedSteps.count) failed), so the preset was not applied.")
        }
        if !report.readBackOk {
            throw MCPRefusal("Could not verify the imported preset on the pedal (no fresh read-back reply). \(report.appliedSteps) step(s) were sent and \(report.failedSteps.count) failed; read the current preset to check its state.")
        }

        let diffs = report.mismatches.map(\.description) + report.unverifiedReadbacks
        let verified = report.readBackOk && report.failedSteps.isEmpty && diffs.isEmpty
        let appliedAll = verified

        var resultObj: [String: JSONValue] = [
            "applied": .bool(appliedAll),
            "verified": .bool(verified),
            "number": .number(Double(presetNumber)),
            "name": .string(report.presetName),
            "unsaved": .bool(report.appliedSteps > 0),
            "skipped_slots": .array(report.skippedSlots.map { .string($0.rawValue) }),
            "skipped": .array(report.unapplied.map(JSONValue.string)),
            "failed": .array(report.failedSteps.map(JSONValue.string)),
            "diffs": .array(diffs.map(JSONValue.string)),
            "missing": [
                "capture": report.missingCapture.map(JSONValue.string) ?? .null,
                "cab": report.missingCab.map(JSONValue.string) ?? .null,
            ],
            "preset": currentPreset(),
        ]
        if !appliedAll {
            resultObj["partial"] = .bool(report.appliedSteps > 0)
        }

        let summary = "\(appliedAll ? "imported" : "partially imported") “\(report.presetName)” onto preset \(presetNumber) as unsaved edits"
        return (.object(resultObj), summary)
    }

    // MARK: - list_library_presets

    func listLibraryPresetsTool(_ a: [String: JSONValue]) async throws -> (JSONValue, String) {
        let limit = a["limit"]?.intValue ?? 50
        let offset = a["offset"]?.intValue ?? 0
        let sort = a["sort"]?.stringValue.flatMap(LibrarySortOrder.init(rawValue:)) ?? .updated
        let lib = self.library

        let page: LibraryPresetPage
        do {
            page = try await Task.detached(priority: .userInitiated) {
                try lib.listPresets(limit: limit, offset: offset, sort: sort)
            }.value
        } catch {
            throw MCPRefusal(error.localizedDescription)
        }

        let result: JSONValue = [
            "total": .number(Double(page.total)),
            "offset": .number(Double(page.offset)),
            "limit": .number(Double(page.limit)),
            "library_ready": true,
            "presets": .array(page.presets.map(Self.libraryListItemJSON)),
        ]
        return (result, "listed local library (\(page.total) preset\(page.total == 1 ? "" : "s"))")
    }

    // MARK: - get_library_preset

    func getLibraryPresetTool(_ a: [String: JSONValue]) async throws -> (JSONValue, String) {
        guard let id = a["library_id"]?.stringValue else {
            throw MCPRefusal("library_id is required.")
        }
        let includeRaw = a["include_raw"]?.boolValue ?? true
        let lib = self.library

        let (record, hasIR): (LibraryPresetRecord, Bool)
        do {
            (record, hasIR) = try await Task.detached(priority: .userInitiated) {
                let rec = try lib.getPreset(id: id)
                let ir = lib.hasLocalIR(md5: rec.entry.irMd5)
                return (rec, ir)
            }.value
        } catch {
            throw MCPRefusal(error.localizedDescription)
        }

        let presetOut = includeRaw ? record.preset : LibraryStore.stripRaw(from: record.preset)
        let result: JSONValue = [
            "id": .string(record.id),
            "name": .string(record.entry.name),
            "tags": .array(record.entry.tags.map(JSONValue.string)),
            "folder": record.entry.folder.map(JSONValue.string) ?? .null,
            "favorite": .bool(record.entry.favorite),
            "notes": .string(record.entry.notes ?? ""),
            "added_at": .string(record.entry.addedAt),
            "updated_at": .string(record.entry.updatedAt),
            "has_local_ir": .bool(hasIR),
            "preset": presetOut,
            "warnings": .array(record.warnings.map(Self.findingJSON)),
        ]
        return (result, "read local library preset “\(record.entry.name)” (\(record.id))")
    }

    // MARK: - search_library_presets

    func searchLibraryPresetsTool(_ a: [String: JSONValue]) async throws -> (JSONValue, String) {
        let query = LibrarySearchQuery(
            query: a["query"]?.stringValue,
            tag: a["tag"]?.stringValue,
            folder: a["folder"]?.stringValue,
            capture: a["capture"]?.stringValue,
            cab: a["cab"]?.stringValue,
            effect: a["effect"]?.stringValue,
            source: a["source"]?.stringValue,
            favorite: a["favorite"]?.boolValue,
            sort: .updated,
            limit: a["limit"]?.intValue ?? 50,
            offset: a["offset"]?.intValue ?? 0
        )
        let lib = self.library

        let page: LibraryPresetPage
        do {
            page = try await Task.detached(priority: .userInitiated) {
                try lib.searchPresets(query)
            }.value
        } catch {
            throw MCPRefusal(error.localizedDescription)
        }

        let result: JSONValue = [
            "total": .number(Double(page.total)),
            "offset": .number(Double(page.offset)),
            "limit": .number(Double(page.limit)),
            "library_ready": true,
            "presets": .array(page.presets.map(Self.libraryListItemJSON)),
        ]
        return (result, "searched local library (\(page.total) match\(page.total == 1 ? "" : "es"))")
    }

    // MARK: - save_preset_to_library

    func savePresetToLibraryTool(_ a: [String: JSONValue], load: Int) async throws -> (JSONValue, String) {
        let fromCurrent = a["from_current"]?.boolValue == true
        let hasPreset = a["preset"] != nil
        if fromCurrent && hasPreset {
            throw MCPRefusal("Give either from_current: true or preset, not both.")
        }
        if !fromCurrent && !hasPreset {
            throw MCPRefusal("Give either from_current: true or preset.")
        }

        var presetJSON: JSONValue
        var extraWarnings: [String] = []

        if fromCurrent {
            try stillOn(load)
            let pinnedSound = store.currentSound
            let pinnedConn = store.firstRead.number
            await loadCabLevel()
            guard store.connected, store.firstRead.number == pinnedConn else {
                throw MCPRefusal("The connection to the pedal changed before export started.")
            }
            guard store.stillOn(pinnedSound), store.loads.load == load, !store.loads.loading else {
                throw MCPRefusal("The pedal switched to another preset before export started.")
            }
            switch await store.buildCurrentPresetExportData(
                includeRaw: true,
                includeExpression: true,
                pinnedSound: pinnedSound,
                pinnedConnection: pinnedConn
            ) {
            case .failure(let err):
                throw MCPRefusal(err.message)
            case .success(let payload):
                guard let parsed = try? JSONValue.parse(payload.data) else {
                    throw MCPRefusal("Could not parse exported preset JSON.")
                }
                presetJSON = parsed
                extraWarnings.append(contentsOf: payload.warnings)
            }
        } else {
            presetJSON = a["preset"]!
        }

        // Strip cab.wav when saving into the managed library (never leave dangling relative WAV links).
        let (strippedJSON, strippedWav) = LibraryStore.stripWav(from: presetJSON)
        presetJSON = strippedJSON
        if strippedWav {
            extraWarnings.append("Stripped cab.wav reference when saving into the local library.")
        }

        // Optional name override updates both preset.name (1..64 UTF-8 bytes) and sidecar entry name.
        var overrideName: String? = nil
        if let rawName = a["name"]?.stringValue {
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.utf8.count <= 64 else {
                throw MCPRefusal("name must be non-empty text (1 to 64 bytes).")
            }
            overrideName = trimmed
            if case .object(var root) = presetJSON, case .object(var presetObj) = root["preset"] {
                presetObj["name"] = .string(trimmed)
                root["preset"] = .object(presetObj)
                presetJSON = .object(root)
            }
        }

        let tags = a["tags"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let folder = a["folder"]?.stringValue
        let notes = a["notes"]?.stringValue
        let favorite = a["favorite"]?.boolValue ?? false
        let metadata = LibraryPresetMetadata(
            name: overrideName,
            tags: tags,
            folder: folder,
            notes: notes,
            favorite: favorite
        )
        let lib = self.library
        let docToSave = presetJSON

        let saved: LibrarySaveResult
        do {
            saved = try await Task.detached(priority: .userInitiated) {
                try lib.savePreset(json: docToSave, metadata: metadata)
            }.value
        } catch {
            throw MCPRefusal(error.localizedDescription)
        }

        let warnings = extraWarnings + saved.warnings.map { ($0.path.isEmpty ? "" : "\($0.path): ") + $0.message }
        let result: JSONValue = [
            "saved": true,
            "id": .string(saved.id),
            "name": .string(saved.entry.name),
            "tags": .array(saved.entry.tags.map(JSONValue.string)),
            "folder": saved.entry.folder.map(JSONValue.string) ?? .null,
            "warnings": .array(warnings.map(JSONValue.string)),
        ]
        return (result, "saved “\(saved.entry.name)” to local library (\(saved.id))")
    }

    // MARK: - Helpers

    private func readLibraryRecord(id: String) async throws -> LibraryPresetRecord {
        let lib = self.library
        do {
            return try await Task.detached(priority: .userInitiated) {
                try lib.getPreset(id: id)
            }.value
        } catch {
            throw MCPRefusal(error.localizedDescription)
        }
    }

    private func makeImportEnvironment(library lib: Library?) -> PresetImportEnvironment {
        PresetImportEnvironment(
            captureSlotNames: store.metadata?.captureNames ?? [],
            cabSlotNames: store.metadata?.irNames ?? [],
            library: lib,
            currentCabMic: store.cab.mic,
            currentCabPosition: store.cab.position,
            firmware: store.state?.firmware,
            tempoIsGlobal: store.tempoIsGlobal,
            externalMidiClock: store.tempoLocked
        )
    }

    private func buildPedalCheck(preset p: JSONValue, plan: PresetImportPlan, library lib: Library?) -> JSONValue {
        let wantHash = p["capture"]?["hash"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wantCapName = p["capture"]?["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let capFac = lib?.factoryCaptures.first { item in
            (wantHash != nil && item.hash.lowercased() == wantHash) || (!wantCapName.isEmpty && item.name.caseInsensitiveCompare(wantCapName) == .orderedSame)
        }
        let capUsr = capFac != nil ? nil : lib?.userCaptures.first { item in
            (wantHash != nil && item.hash.lowercased() == wantHash) || (!wantCapName.isEmpty && item.name.caseInsensitiveCompare(wantCapName) == .orderedSame)
        }
        let capLib = capFac ?? capUsr
        let capLibByHash = capLib != nil && wantHash != nil && capLib!.hash.lowercased() == wantHash

        let capSlot: Int? = {
            if case .selectSlot(let slot, _) = plan.capture { return slot }
            return nil
        }()
        let capFound = capSlot != nil || capLib != nil
        let capMatchBy: String = {
            if capSlot != nil { return plan.captureMatchedBy }
            if capLib != nil { return capLibByHash ? "hash" : "name" }
            return "none"
        }()
        let capSource: String? = capFac != nil ? "factory" : (capUsr != nil ? "user" : nil)

        let wantCabName = p["cab"]?["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cabFac = !wantCabName.isEmpty ? lib?.factoryIRs.first { $0.name.caseInsensitiveCompare(wantCabName) == .orderedSame } : nil
        let cabUsr = cabFac == nil && !wantCabName.isEmpty ? lib?.userIRs.first { $0.name.caseInsensitiveCompare(wantCabName) == .orderedSame } : nil
        let cabLib = cabFac ?? cabUsr
        let cabSlot: Int? = {
            if case .selectSlot(let slot, _, _, _, _) = plan.cab { return slot }
            return nil
        }()
        let cabFound = cabSlot != nil || cabLib != nil
        let cabSource: String? = cabFac != nil ? "factory" : (cabUsr != nil ? "user" : nil)

        let unknownEffects: [JSONValue] = Slot.allCases.compactMap { slot in
            guard case .skipNewer(let id)? = plan.effects[slot] else { return nil }
            return ["slot": .string(slot.rawValue), "id": .number(Double(id))]
        }

        let capUsers: JSONValue = {
            guard let capSlot, let usage = store.usage else { return .null }
            return .array((usage.captures[capSlot] ?? []).sorted().map { .number(Double($0 + 1)) })
        }()
        let cabUsers: JSONValue = {
            guard let cabSlot, let usage = store.usage else { return .null }
            return .array((usage.cabs[cabSlot] ?? []).sorted().map { .number(Double($0 + 1)) })
        }()

        return [
            "connected": true,
            "capture": [
                "found": .bool(capFound),
                "match_by": .string(capMatchBy),
                "slot": capSlot.map { .number(Double($0)) } ?? .null,
                "in_library": .bool(capLib != nil),
                "source": capSource.map(JSONValue.string) ?? .null,
            ],
            "cab": [
                "found": .bool(cabFound),
                "slot": cabSlot.map { .number(Double($0)) } ?? .null,
                "in_library": .bool(cabLib != nil),
                "source": cabSource.map(JSONValue.string) ?? .null,
                "mic_differs": .bool(plan.cabMicDiffers),
            ],
            "unknown_effects": .array(unknownEffects),
            "shared_slot_impact": [
                "capture_slot_users": capUsers,
                "cab_slot_users": cabUsers,
            ],
        ]
    }

    private func buildImportDialogLines(plan: PresetImportPlan, presetNumber: Int, options: PresetImportOptions) -> [String] {
        var lines: [String] = []
        lines.append("Nothing is saved on the pedal until you click Save.")
        if store.dirtyForPrompt {
            lines.append("Preset \(presetNumber) currently has unsaved edits; importing will replace them.")
        }

        // Loudness jump notices so the user explicitly sees and confirms real numbers before applying.
        let eps = 1e-6
        let curLevel = MCPToneState.knob(store.amp[.level] ?? 0)
        let nextLevel = MCPToneState.knob(plan.ampRaw[.level] ?? 0)
        if nextLevel > curLevel + safety.ampLevelStep + eps {
            lines.append("Loudness change: Amp Level rises from \(String(format: "%.1f", curLevel)) to \(String(format: "%.1f", nextLevel)).")
        }
        let curVol = (store.captureVolumeDb * 10).rounded() / 10
        let nextVol = (Capture.rawToDb(plan.captureVolumeRaw) * 10).rounded() / 10
        if nextVol > curVol + safety.captureVolumeDbStep + eps || (nextVol > safety.captureVolumeDbMax + eps && nextVol > curVol + eps) {
            lines.append("Loudness change: Capture volume rises from \(Self.formatDb(curVol)) to \(Self.formatDb(nextVol)).")
        }
        if store.cab.known.contains(.level), plan.applyCabTone {
            let curCab = (store.cab.levelDb * 10).rounded() / 10
            let nextCab = (Cab.levelNormalizedToDb(Double(plan.cabLevelNorm)) * 10).rounded() / 10
            if nextCab > curCab + safety.cabLevelDbStep + eps || (nextCab > safety.cabLevelDbMax + eps && nextCab > curCab + eps) {
                lines.append("Loudness change: Cab level rises from \(Self.formatDb(curCab)) to \(Self.formatDb(nextCab)).")
            }
        }

        if case .selectSlot(let slot, _, _, _, true) = plan.cab, plan.cabMicDiffers {
            lines.append("Shared cab slot \(slot) microphone will NOT be changed by import_preset (use set_cab_mic separately if wanted).")
        }
        if plan.hasExpressionInPreset {
            lines.append(options.applyExpression
                ? "Expression pedal assignments from the preset will be applied as live edits."
                : "Expression pedal assignments in this preset will not be applied (apply_expression is off).")
        }
        for w in plan.warnings where !lines.contains(w) { lines.append(w) }
        for u in plan.unapplied where !lines.contains(u) { lines.append(u) }
        return lines
    }

    private static func formatDb(_ v: Double) -> String {
        v >= 0 ? String(format: "+%.1f dB", v) : String(format: "%.1f dB", v)
    }

    private static func findingJSON(_ f: PresetFormatFinding) -> JSONValue {
        ["code": .string(f.code), "path": .string(f.path), "message": .string(f.message)]
    }

    private static func libraryListItemJSON(_ item: LibraryPresetListItem) -> JSONValue {
        [
            "id": .string(item.id),
            "name": .string(item.name),
            "tags": .array(item.tags.map(JSONValue.string)),
            "folder": item.folder.map(JSONValue.string) ?? .null,
            "favorite": .bool(item.favorite),
            "tempo_bpm": item.tempoBpm.map(JSONValue.number) ?? .null,
            "capture_name": item.captureName.map(JSONValue.string) ?? .null,
            "cab_name": item.cabName.map(JSONValue.string) ?? .null,
            "effects": .array(item.effects.map(JSONValue.string)),
            "format_version": .string(item.formatVersion),
            "updated_at": .string(item.updatedAt),
        ]
    }
}
