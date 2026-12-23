// End-to-end tests for all 7 MCP contract v2 preset & local library tools (item 332, Phase A5):
//   export_current_preset, inspect_preset, import_preset,
//   list_library_presets, get_library_preset, search_library_presets, save_preset_to_library
//
// Runs through the real AgentBridge + PedalStore + LibraryStore + Session + FakePedal (no window, no Bluetooth).

import XCTest
import NanoCore

@MainActor
final class AgentPresetToolsTests: XCTestCase {
    private static let repoRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private func formatExampleJSON(_ name: String) throws -> JSONValue {
        let data = try Data(contentsOf: Self.repoRoot.appending(path: "format/examples").appending(path: name))
        return try JSONValue.parse(data)
    }

    private func makeOfflineBridge() throws -> (AgentBridge, LibraryStore, URL) {
        UserDefaults.standard.set(true, forKey: "ai.noActivate")
        let base = FileManager.default.temporaryDirectory.appending(path: "nano-agent-offline-\(UUID().uuidString)")
        let log = base.appending(path: "activity.log")
        let libDir = base.appending(path: "Nano Cortex Library", directoryHint: .isDirectory)
        let library = LibraryStore(rootURL: libDir)
        let store = PedalStore(logFile: log)
        let contractURL = try XCTUnwrap(Bundle(for: StoreRig.self).url(forResource: "tools", withExtension: "json"))
        let contract = try MCPContract(data: Data(contentsOf: contractURL))
        let bridge = AgentBridge(store: store, cloud: CloudController(offline: true), contract: contract, library: library)
        return (bridge, library, base)
    }

    // MARK: - Format versions (format/FORMAT.md, "Versions")

    func testFormatVersionsThroughTheTools() async throws {
        let (bridge, library, tempDir) = try makeOfflineBridge()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        guard case .object(let root) = try formatExampleJSON("blues-club.nano-preset.json") else { return XCTFail("not an object") }
        func preset(_ version: String) -> JSONValue {
            var copy = root
            copy["formatVersion"] = .string(version)
            return .object(copy)
        }

        for (version, expected) in [("1.0", 0), ("1.0-draft.1", 0), ("1.1", 1), ("1.10", 1)] {
            let inspected = try await bridge.call("inspect_preset", args: ["preset": preset(version)], client: "claude-code").get()
            XCTAssertEqual(inspected["ok"], true, version)
            XCTAssertEqual(inspected["format_version"], .string(version))
            XCTAssertEqual(inspected["warnings"]?.arrayValue?.filter { $0["code"] == "format.newer" }.count, expected, version)

            // Stored as 1.0, but the answer still says the file was newer.
            let saved = try await bridge.call("save_preset_to_library", args: ["preset": preset(version), "name": "Renamed"], client: "claude-code").get()
            let warnings = saved["warnings"]?.arrayValue?.compactMap(\.stringValue) ?? []
            XCTAssertEqual(warnings.filter { $0.hasPrefix("formatVersion: The file has version \(version) of the format") }.count, expected, "\(warnings)")
            let id = try XCTUnwrap(saved["id"]?.stringValue)
            XCTAssertEqual(try library.getPreset(id: id).preset["formatVersion"], "1.0")
            let got = try await bridge.call("get_library_preset", args: ["library_id": .string(id)], client: "claude-code").get()
            XCTAssertEqual(got["preset"]?["formatVersion"], "1.0")
        }

        for version in ["1.0\n", "1.01", "1.0-draft.2", "2.0"] {
            let inspected = try await bridge.call("inspect_preset", args: ["preset": preset(version)], client: "claude-code").get()
            XCTAssertEqual(inspected["ok"], false, version)
            XCTAssertEqual(inspected["errors"]?.arrayValue?.map { $0["code"] }, ["format.version"], version)
            if case .success = await bridge.call("save_preset_to_library", args: ["preset": preset(version)], client: "claude-code") {
                XCTFail("\(version.debugDescription) must be refused")
            }
        }
        XCTAssertEqual(try library.loadIndex().entries.count, 4)
    }

    // MARK: - Offline tools (zero pedal / disconnected)

    func testOfflineLibraryAndInspectToolsWorkDisconnected() async throws {
        let (bridge, library, tempDir) = try makeOfflineBridge()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let blues = try formatExampleJSON("blues-club.nano-preset.json")
        let hand = try formatExampleJSON("hand-written.nano-preset.json")
        let cloud = try formatExampleJSON("cloud-references.nano-preset.json")

        // 1. Disconnected pedal-only tools must refuse with errors.notConnected
        let notConnected = bridge.contract!.errors.notConnected
        if case .failure(let err) = await bridge.call("export_current_preset", args: [:], client: "claude-code") {
            XCTAssertEqual(err.message, notConnected)
        } else { XCTFail("export_current_preset must require pedal") }

        if case .failure(let err) = await bridge.call("import_preset", args: ["preset": blues], client: "claude-code") {
            XCTAssertEqual(err.message, notConnected)
        } else { XCTFail("import_preset must require pedal") }

        if case .failure(let err) = await bridge.call("save_preset_to_library", args: ["from_current": true], client: "claude-code") {
            XCTAssertEqual(err.message, notConnected)
        } else { XCTFail("save_preset_to_library(from_current: true) must require pedal") }

        // 2. save_preset_to_library works offline with inline preset JSON and strips cab.wav
        let savedCloud = try await bridge.call("save_preset_to_library", args: [
            "preset": cloud,
            "name": "Cloud Ambient",
            "tags": ["ambient", "cloud"],
            "folder": "Studio",
            "notes": "Delay tails",
            "favorite": true,
        ], client: "claude-code").get()
        XCTAssertEqual(savedCloud["saved"], true)
        let cloudID = try XCTUnwrap(savedCloud["id"]?.stringValue)
        XCTAssertTrue(LibraryStore.isValidPresetID(cloudID))
        XCTAssertEqual(savedCloud["name"], "Cloud Ambient")
        XCTAssertEqual(savedCloud["folder"], "Studio")
        let cloudWarnings = savedCloud["warnings"]?.arrayValue?.compactMap(\.stringValue) ?? []
        XCTAssertTrue(cloudWarnings.contains { $0.contains("cab.wav") }, "Expected cab.wav strip warning: \(cloudWarnings)")

        let savedBlues = try await bridge.call("save_preset_to_library", args: [
            "preset": blues,
            "tags": ["blues", "live"],
            "folder": "Live Set",
            "notes": "Neck pickup",
            "favorite": true,
        ], client: "claude-code").get()
        let bluesID = try XCTUnwrap(savedBlues["id"]?.stringValue)
        XCTAssertNotEqual(bluesID, cloudID)

        let savedHand = try await bridge.call("save_preset_to_library", args: [
            "preset": hand,
            "tags": ["rock"],
            "folder": "Studio",
            "favorite": false,
        ], client: "claude-code").get()
        let handID = try XCTUnwrap(savedHand["id"]?.stringValue)

        // Saving the same preset again must never overwrite (always new opaque ID)
        let savedBlues2 = try await bridge.call("save_preset_to_library", args: ["preset": blues], client: "claude-code").get()
        XCTAssertNotEqual(savedBlues2["id"]?.stringValue, bluesID)

        // 3. list_library_presets works offline with sorting & pagination
        let listed = try await bridge.call("list_library_presets", args: ["limit": 2, "offset": 0, "sort": "name"], client: "claude-code").get()
        XCTAssertEqual(listed["total"]?.intValue, 4)
        XCTAssertEqual(listed["limit"]?.intValue, 2)
        XCTAssertEqual(listed["offset"]?.intValue, 0)
        XCTAssertEqual(listed["library_ready"], true)
        XCTAssertEqual(listed["presets"]?.arrayValue?.count, 2)

        // 4. get_library_preset works offline, strips raw when include_raw: false, and checks has_local_ir
        let gotFull = try await bridge.call("get_library_preset", args: ["library_id": .string(bluesID), "include_raw": true], client: "claude-code").get()
        XCTAssertEqual(gotFull["id"], .string(bluesID))
        XCTAssertEqual(gotFull["name"], "Blues Club")
        XCTAssertEqual(gotFull["folder"], "Live Set")
        XCTAssertEqual(gotFull["notes"], "Neck pickup")
        XCTAssertEqual(gotFull["favorite"], true)
        XCTAssertEqual(gotFull["has_local_ir"], false)
        XCTAssertNotNil(gotFull["preset"]?["preset"]?["amp"]?["gain"]?["raw"])

        let gotNoRaw = try await bridge.call("get_library_preset", args: ["library_id": .string(bluesID), "include_raw": false], client: "claude-code").get()
        XCTAssertNil(gotNoRaw["preset"]?["preset"]?["amp"]?["gain"]?["raw"], "include_raw: false must strip raw when value is present")
        XCTAssertNotNil(gotNoRaw["preset"]?["preset"]?["amp"]?["gain"]?["value"])

        // Verify cab.wav was actually stripped from the saved cloud preset file on disk
        let gotCloud = try await bridge.call("get_library_preset", args: ["library_id": .string(cloudID)], client: "claude-code").get()
        XCTAssertNil(gotCloud["preset"]?["preset"]?["cab"]?["wav"])
        XCTAssertEqual(gotCloud["preset"]?["preset"]?["name"], "Cloud Ambient")

        // 5. search_library_presets works offline across every filter
        let byTag = try await bridge.call("search_library_presets", args: ["tag": "ROCK"], client: "claude-code").get()
        XCTAssertEqual(byTag["presets"]?.arrayValue?.map { $0["id"]?.stringValue }, [handID])

        let byFolderFav = try await bridge.call("search_library_presets", args: ["folder": "studio", "favorite": true], client: "claude-code").get()
        XCTAssertEqual(byFolderFav["presets"]?.arrayValue?.map { $0["id"]?.stringValue }, [cloudID])

        let byQuery = try await bridge.call("search_library_presets", args: ["query": "neck pickup"], client: "claude-code").get()
        XCTAssertEqual(byQuery["presets"]?.arrayValue?.map { $0["id"]?.stringValue }, [bluesID])

        let byEffect = try await bridge.call("search_library_presets", args: ["effect": "analog delay"], client: "claude-code").get()
        XCTAssertGreaterThanOrEqual(byEffect["total"]?.intValue ?? 0, 1)

        // 6. inspect_preset works offline (inline & library_id) and returns ok:false for invalid preset JSON
        let inspectedLib = try await bridge.call("inspect_preset", args: ["library_id": .string(bluesID)], client: "claude-code").get()
        XCTAssertEqual(inspectedLib["ok"], true)
        XCTAssertEqual(inspectedLib["format_version"], .string(NanoPresetChecker.version))
        XCTAssertEqual(inspectedLib["summary"]?["name"], "Blues Club")
        XCTAssertEqual(inspectedLib["summary"]?["tempo_bpm"], 96)
        XCTAssertEqual(inspectedLib["summary"]?["cab"]?["mic"], "Dynamic 57")
        XCTAssertEqual(inspectedLib["pedal_check"], .null)

        let inspectedBad = try await bridge.call("inspect_preset", args: ["preset": ["format": "nano-preset", "formatVersion": "9.9"]], client: "claude-code").get()
        XCTAssertEqual(inspectedBad["ok"], false)
        XCTAssertEqual(inspectedBad["summary"], .null)
        XCTAssertFalse((inspectedBad["errors"]?.arrayValue ?? []).isEmpty)

        // Both or neither preset/library_id -> refusal
        if case .success = await bridge.call("inspect_preset", args: [:], client: "claude-code") {
            XCTFail("inspect_preset with neither preset nor library_id must refuse")
        }
        if case .success = await bridge.call("inspect_preset", args: ["preset": blues, "library_id": .string(bluesID)], client: "claude-code") {
            XCTFail("inspect_preset with both preset and library_id must refuse")
        }

        // Strict untrimmed library_id check at MCP schema boundary
        for badID in ["p_0123abcd\n", "p_0123ABCD", "../evil123", "p_123"] {
            if case .success = await bridge.call("get_library_preset", args: ["library_id": .string(badID)], client: "claude-code") {
                XCTFail("Expected get_library_preset to reject \(badID.debugDescription)")
            }
        }

        // Security guard: forbidden capture/privacy/sidecar/unknown fields rejected by save_preset_to_library
        if case .object(var withWeights) = hand {
            withWeights["x-weights"] = .array([.number(0.1), .number(0.2)])
            if case .success = await bridge.call("save_preset_to_library", args: ["preset": .object(withWeights)], client: "claude-code") {
                XCTFail("save_preset_to_library must reject capture payload fields")
            }
        }
        if case .object(var withSidecar) = hand {
            withSidecar["x-tags"] = .array(["inline-tag"])
            if case .success = await bridge.call("save_preset_to_library", args: ["preset": .object(withSidecar)], client: "claude-code") {
                XCTFail("save_preset_to_library must reject sidecar fields inside preset JSON")
            }
        }
        if case .object(var withExtra) = hand {
            withExtra["unexpectedField"] = "nope"
            if case .success = await bridge.call("save_preset_to_library", args: ["preset": .object(withExtra)], client: "claude-code") {
                XCTFail("save_preset_to_library must reject unknown extra fields")
            }
        }
        _ = library
    }

    // MARK: - export_current_preset & save_preset_to_library(from_current: true)

    func testExportCurrentPresetAndSaveFromCurrent() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.mutate { s in
                s.amp = [.gain: 150, .bass: 115, .mid: 140, .treble: 153, .level: 133]
                s.captureSlot = 3
                s.cabSlot = 1
                s.cabMic = "Ribbon 160"
                s.cabPosition = 4
                s.gateOn = true
                s.gateReduction = 25
                s.tempo = 104.5
                s.expression[s.presetIndex] = ExpressionAssignments(
                    ranges: [.gain: .init(inverted: false, min: 30, max: 200)],
                    bypasses: [.pre1: .heelToe(inverted: false, delayMs: 500)]
                )
            }
            _ = await rig.store.refreshState()
            try await rig.settled()

            let exp = try await rig.call("export_current_preset", [
                "include_raw": true,
                "include_expression": true,
                "meta": ["author": "Anup", "description": "Live crunch"],
            ]).get()
            let presetDoc = try XCTUnwrap(exp["preset"])
            XCTAssertEqual(presetDoc["format"], "nano-preset")
            XCTAssertEqual(presetDoc["formatVersion"], .string(NanoPresetChecker.version))
            XCTAssertEqual(presetDoc["meta"]?["author"], "Anup")
            XCTAssertEqual(presetDoc["meta"]?["description"], "Live crunch")
            XCTAssertEqual(presetDoc["preset"]?["cab"]?["mic"], "Ribbon 160")
            XCTAssertEqual(presetDoc["preset"]?["cab"]?["position"], 4)
            XCTAssertNotNil(presetDoc["preset"]?["expression"])
            XCTAssertEqual(exp["incomplete"], ["irPhase", "usbMidiOut"])
            // Bypassed pre2 must appear in unread_slots and NEVER be queried over BLE!
            XCTAssertEqual(exp["unread_slots"], ["pre2"])
            let bypassedReads = await rig.pedal.bypassedReads
            XCTAssertEqual(bypassedReads, 0)
            // Privacy: never leak serial or pedal name
            XCTAssertFalse(presetDoc.compact.contains("NP00"))
            XCTAssertFalse(presetDoc.compact.contains("Demo pedal"))

            // include_raw: false + include_expression: false
            let expNoRaw = try await rig.call("export_current_preset", [
                "include_raw": false,
                "include_expression": false,
            ]).get()
            XCTAssertNil(expNoRaw["preset"]?["preset"]?["amp"]?["gain"]?["raw"])
            XCTAssertNil(expNoRaw["preset"]?["preset"]?["expression"])

            // save_preset_to_library with from_current: true
            let saved = try await rig.call("save_preset_to_library", [
                "from_current": true,
                "tags": ["live"],
                "folder": "Gig",
            ]).get()
            XCTAssertEqual(saved["saved"], true)
            let savedID = try XCTUnwrap(saved["id"]?.stringValue)
            XCTAssertTrue(LibraryStore.isValidPresetID(savedID))

            // inspect_preset enriched with pedal_check while connected
            let inspected = try await rig.call("inspect_preset", ["library_id": .string(savedID)]).get()
            XCTAssertEqual(inspected["ok"], true)
            let check = try XCTUnwrap(inspected["pedal_check"])
            XCTAssertEqual(check["connected"], true)
            XCTAssertEqual(check["capture"]?["found"], true)
            XCTAssertEqual(check["capture"]?["slot"]?.intValue, 3)
            XCTAssertEqual(check["cab"]?["found"], true)
            XCTAssertEqual(check["cab"]?["slot"]?.intValue, 1)
            XCTAssertEqual(check["cab"]?["mic_differs"], false)
        }
    }

    // MARK: - import_preset (confirm, unsaved edits only, apply_expression default false, missing_*, cancel, preset switch, honest errors)

    func testImportPresetConfirmCancelAndApplyExpressionDefaultFalse() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 10
            let hand = try formatExampleJSON("hand-written.nano-preset.json")

            // Add expression assignments to the preset JSON to verify default apply_expression: false skips them!
            var presetWithExpr = hand
            if case .object(var root) = presetWithExpr, case .object(var p) = root["preset"] {
                p["expression"] = [
                    "sweeps": ["gain": ["heel": ["raw": 20], "toe": ["raw": 220], "inverted": false]],
                    "switches": [:],
                ]
                // Raise amp level to 9.5 so loudness jump notice appears in confirmation dialog
                if case .object(var amp) = p["amp"] {
                    amp["level"] = ["value": 9.5, "raw": 242]
                    p["amp"] = .object(amp)
                }
                root["preset"] = .object(p)
                presetWithExpr = .object(root)
            }

            // Plant an existing expression assignment on the pedal that must survive apply_expression: false
            let existingExpr = ExpressionAssignments(
                ranges: [.bass: .init(inverted: true, min: 10, max: 90)],
                bypasses: [:]
            )
            await rig.pedal.mutate { s in
                s.amp[.level] = 100
                s.expression[s.presetIndex] = existingExpr
            }
            _ = await rig.store.refreshState()
            try await rig.settled()

            // 1. Cancel in dialog -> errors.cancelled and ZERO writes
            let writesBeforeCancel = await rig.sent()
            let cancelTask = Task {
                await rig.bridge.call("import_preset", args: ["preset": presetWithExpr], client: "claude-code")
            }
            try await rig.until("import_preset prompt opens") { rig.store.agentPrompt != nil }
            let prompt = try XCTUnwrap(rig.store.agentPrompt)
            XCTAssertEqual(prompt.tool, "import_preset")
            XCTAssertEqual(prompt.askedBy, "Claude Code")
            XCTAssertTrue(prompt.title.contains("unsaved edits"), prompt.title)
            XCTAssertTrue(prompt.lines.contains { $0.contains("Nothing is saved on the pedal") }, "\(prompt.lines)")
            XCTAssertTrue(prompt.lines.contains { $0.contains("Loudness change") }, "\(prompt.lines)")
            XCTAssertTrue(prompt.lines.contains { $0.contains("apply_expression is off") }, "\(prompt.lines)")
            rig.store.answerAgentPrompt(false)

            let cancelOutcome = await cancelTask.value
            if case .failure(let err) = cancelOutcome {
                XCTAssertEqual(err.message, rig.bridge.contract!.errors.cancelled)
            } else { XCTFail("Expected cancellation refusal") }
            // Allow at most read-only library/cab queries; zero edit/save writes!
            let cancelTypes = await rig.types(since: writesBeforeCancel)
            XCTAssertFalse(cancelTypes.contains(3))
            XCTAssertFalse(cancelTypes.contains(26))

            // 2. Confirm with default apply_expression: false and missing_capture: "off"
            let writesBeforeConfirm = await rig.sent()
            let confirmTask = Task {
                await rig.bridge.call("import_preset", args: [
                    "preset": presetWithExpr,
                    "missing_capture": "off",
                ], client: "claude-code")
            }
            try await rig.until("import_preset prompt opens again") { rig.store.agentPrompt != nil }
            rig.store.answerAgentPrompt(true)

            let imported = try await confirmTask.value.get()
            XCTAssertEqual(imported["applied"], true, "\(imported)")
            XCTAssertEqual(imported["verified"], true, "\(imported)")
            XCTAssertEqual(imported["unsaved"], true)
            XCTAssertEqual(imported["name"], "Hand Written")
            XCTAssertEqual(imported["missing"]?["capture"], "off")
            XCTAssertEqual(imported["missing"]?["cab"], .null)

            // Verify zero Save frames, zero Rename frames, zero bypassed FX reads, zero shared cab mic writes (type 94 field 3)
            let sentTypes = await rig.types(since: writesBeforeConfirm)
            XCTAssertFalse(sentTypes.contains(3), "import_preset must NEVER send Save (type 3)")
            XCTAssertFalse(sentTypes.contains(111), "import_preset must NEVER send Rename (type 111)")
            let sentFrames = await rig.pedal.writes.dropFirst(writesBeforeConfirm)
            let micWrites = sentFrames.filter { bytes in
                Frame.type(of: bytes) == 94 && (Frame.body(of: bytes).map { ProtoFields.parse($0).message(3) != nil } ?? false)
            }
            XCTAssertEqual(micWrites.count, 0, "import_preset must NEVER mutate shared cab-slot mic (type 94 field 3)")
            let bypassed = await rig.pedal.bypassedReads
            XCTAssertEqual(bypassed, 0, "import_preset must NEVER query off-FX values")

            let finalState = await rig.pedal.state
            XCTAssertEqual(finalState.captureSlot, 0, "missing_capture: off must bypass capture")
            XCTAssertFalse(rig.store.captureOn, "missing_capture: off must bypass capture in store")
            XCTAssertEqual(finalState.amp[.level], 242)
            // Expression was NOT overwritten because apply_expression defaulted to false!
            XCTAssertEqual(finalState.expression[finalState.presetIndex], existingExpr)

            // 3. Explicit apply_expression: true DOES apply and verify expression
            let exprTask = Task {
                await rig.bridge.call("import_preset", args: [
                    "preset": presetWithExpr,
                    "missing_capture": "keep",
                    "apply_expression": true,
                ], client: "claude-code")
            }
            try await rig.until("import_preset prompt opens for expression") { rig.store.agentPrompt != nil }
            rig.store.answerAgentPrompt(true)
            let exprImported = try await exprTask.value.get()
            XCTAssertEqual(exprImported["applied"], true, "\(exprImported)")
            let stateAfterExpr = await rig.pedal.state
            XCTAssertEqual(stateAfterExpr.expression[stateAfterExpr.presetIndex]?.ranges[.gain], .init(inverted: false, min: 20, max: 220))
        }
    }

    func testImportPresetRefusesIfPresetSwitchesWhileDialogIsOpen() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 10
            await rig.pedal.rememberPresets()
            let hand = try formatExampleJSON("hand-written.nano-preset.json")

            let task = Task {
                await rig.bridge.call("import_preset", args: ["preset": hand], client: "claude-code")
            }
            try await rig.until("import_preset dialog opens") { rig.store.agentPrompt != nil }

            // User steps on footswitch to preset 5 while confirmation dialog is open!
            await rig.pedal.pressFootswitch(to: 5)
            try await rig.until("store switched to preset 5") { rig.store.presetIndex == 5 }
            let writesAtConfirm = await rig.sent()
            let gainBefore = await rig.pedal.state.amp[.gain]

            rig.store.answerAgentPrompt(true)
            let outcome = await task.value
            if case .failure(let err) = outcome {
                XCTAssertTrue(err.message.contains("switched to another preset"), err.message)
            } else {
                XCTFail("import_preset must refuse when preset switched while dialog was open")
            }
            let writesAfter = await rig.types(since: writesAtConfirm)
            XCTAssertFalse(writesAfter.contains(26), "Must send ZERO amp writes to the new preset")
            let gainAfter = await rig.pedal.state.amp[.gain]
            XCTAssertEqual(gainAfter, gainBefore)
        }
    }

    func testImportPresetNeverReportsAppliedOnTotalWriteFailureOrAbsentVerification() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 10
            let hand = try formatExampleJSON("hand-written.nano-preset.json")

            // 1. Total write failure -> must refuse and never mark preset dirty
            await rig.pedal.mutate { $0.dirty = false; $0.tempo = 120 }
            _ = await rig.store.refreshState()
            try await rig.settled()

            let failTask = Task {
                await rig.bridge.call("import_preset", args: ["preset": hand], client: "claude-code")
            }
            try await rig.until("dialog opens for total write failure") { rig.store.agentPrompt != nil }
            // Fail all edit write frame types during execution
            for t: UInt32 in [26, 28, 31, 93, 99, 102, 130, 146] { rig.gate.fail(t, 50) }
            rig.store.answerAgentPrompt(true)

            let failOutcome = await failTask.value
            rig.gate.open()
            if case .failure(let err) = failOutcome {
                XCTAssertTrue(err.message.lowercased().contains("failed"), err.message)
            } else {
                XCTFail("import_preset must refuse on total write failure: \(failOutcome)")
            }
            XCTAssertFalse(rig.store.dirty, "Total write failure must not mark preset dirty")

            // 2. Absent read-back verification -> must refuse and never claim applied:true
            let noVerifyTask = Task {
                await rig.bridge.call("import_preset", args: ["preset": hand], client: "claude-code")
            }
            try await rig.until("dialog opens for absent read-back") { rig.store.agentPrompt != nil }
            // Fail type-1 state read-back after writes
            rig.gate.fail(1, 10)
            rig.store.answerAgentPrompt(true)

            let noVerifyOutcome = await noVerifyTask.value
            rig.gate.open()
            if case .failure(let err) = noVerifyOutcome {
                XCTAssertTrue(err.message.lowercased().contains("verify") || err.message.lowercased().contains("read-back"), err.message)
            } else {
                XCTFail("import_preset must refuse when read-back verification is absent: \(noVerifyOutcome)")
            }
        }
    }

    // MARK: - Astra PR #53 review regressions (P1-1, P1-2, P1-3)

    /// P1-1a: Live edits (amp, gate, capture) followed immediately by export_current_preset / save_preset_to_library
    /// WITHOUT an intermediate state refresh must export the NEW live values, not stale cached StateDump fields.
    func testLiveEditsExportAndSaveWithoutStateRefresh() async throws {
        try await StoreRig.with { rig in
            // Make live edits directly through MCP tools (without calling refreshState afterwards).
            _ = try await rig.call("set_amp", ["gain": 7.5, "bass": 3.0, "mid": 6.5, "treble": 8.0, "volume_db": -4.5]).get()
            _ = try await rig.call("set_gate", ["on": true, "reduction": 42]).get()
            _ = try await rig.call("use_capture_slot", ["on": false]).get()

            let exported = try await rig.call("export_current_preset", ["include_expression": false]).get()
            let p = try XCTUnwrap(exported["preset"]?["preset"])
            XCTAssertEqual(p["amp"]?["gain"]?["value"]?.numberValue ?? -1, 7.5, accuracy: 0.1)
            XCTAssertEqual(p["amp"]?["bass"]?["value"]?.numberValue ?? -1, 3.0, accuracy: 0.1)
            XCTAssertEqual(p["amp"]?["mid"]?["value"]?.numberValue ?? -1, 6.5, accuracy: 0.1)
            XCTAssertEqual(p["amp"]?["treble"]?["value"]?.numberValue ?? -1, 8.0, accuracy: 0.1)
            XCTAssertEqual(p["capture"]?["volume"]?["value"]?.numberValue ?? 99, -4.5, accuracy: 0.2)
            XCTAssertEqual(p["capture"]?["on"], false)
            XCTAssertEqual(p["gate"]?["on"], true)
            XCTAssertEqual(p["gate"]?["reduction"]?["value"]?.intValue, 42)

            let saved = try await rig.call("save_preset_to_library", ["from_current": true]).get()
            let id = try XCTUnwrap(saved["id"]?.stringValue)
            let fetched = try await rig.call("get_library_preset", ["library_id": .string(id)]).get()
            let savedP = try XCTUnwrap(fetched["preset"]?["preset"])
            XCTAssertEqual(savedP["amp"]?["gain"]?["value"]?.numberValue ?? -1, 7.5, accuracy: 0.1)
            XCTAssertEqual(savedP["gate"]?["reduction"]?["value"]?.intValue, 42)
            XCTAssertEqual(savedP["capture"]?["on"], false)
        }
    }

    /// P1-1b: If the pedal switches presets during a failed/throwing readExpression await, export MUST revalidate
    /// the pinned preset/connection and fail cleanly instead of exporting the wrong/stale preset.
    func testExportRefusesWhenPresetSwitchesDuringFailedExpressionRead() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            // Hold and fail type-60 (readExpression) so the await suspends and then throws!
            rig.gate.hold(60)
            rig.gate.fail(60, 1)

            let exportTask = Task {
                await rig.store.buildCurrentPresetExportData(includeExpression: true)
            }
            try await rig.until("expression read reaches gate") { rig.gate.arrived(60) >= 1 }

            // Switch to preset 5 while readExpression is in flight, then let type-60 fail.
            // Note: the pedal's new state read queues behind the held type-60 write, so wait for
            // the store to observe the footswitch load (`loads.loading`) before releasing the gate!
            await rig.pedal.pressFootswitch(to: 5)
            try await rig.until("store saw footswitch preset change") { rig.store.loads.loading }
            rig.gate.open2()

            let result = await exportTask.value
            rig.gate.open()
            if case .failure(let err) = result {
                XCTAssertTrue(err.message.contains("changed") || err.message.contains("disconnected"), err.message)
            } else {
                XCTFail("Export must fail when preset switched during a failed readExpression await")
            }
        }
    }

    /// P1-2: Importing a preset with bypassed cab tone (which the pedal cannot report back while cab is off)
    /// must NOT falsely report applied:true / verified:true over MCP.
    func testImportPresetFlagsUnverifiedBypassedCabTone() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 10
            let offData = try Data(contentsOf: Self.repoRoot.appending(path: "format/tests/valid/everything-off.json"))
            let offJSON = try JSONValue.parse(offData)

            let task = Task {
                await rig.bridge.call("import_preset", args: ["preset": offJSON], client: "claude-code")
            }
            try await rig.until("import_preset dialog opens for everything-off") { rig.store.agentPrompt != nil }
            rig.store.answerAgentPrompt(true)

            let result = try await task.value.get()
            XCTAssertEqual(result["applied"], false, "Must not report applied:true when bypassed cab tone is unverified: \(result)")
            XCTAssertEqual(result["verified"], false, "Must not report verified:true when bypassed cab tone is unverified: \(result)")
            XCTAssertEqual(result["partial"], true)
            let diffs = result["diffs"]?.arrayValue?.compactMap(\.stringValue) ?? []
            XCTAssertTrue(diffs.contains { $0.lowercased().contains("bypassed cab tone") }, "Expected bypassed cab tone gap in diffs: \(diffs)")
        }
    }

    /// P1-3: When a bypassed FX slot's parameter write fails during import, those failed requested parameter values
    /// must NEVER be cached as known or exported on a subsequent export_current_preset.
    func testFailedBypassedFXParamWriteNotCachedAsKnownOnReexport() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 10
            // Build a preset whose ONLY effect is a bypassed Analog Delay in post2 with explicit Mix = 25%.
            let blues = try formatExampleJSON("blues-club.nano-preset.json")
            var onlyOffDelay = blues
            if case .object(var root) = onlyOffDelay,
               case .object(var preset) = root["preset"],
               case .object(var effects) = preset["effects"] {
                effects["pre1"] = .null
                effects["pre2"] = .null
                effects["post1"] = .null
                effects["post3"] = .null
                // post2 stays Analog Delay (id 6010, on: false, params with Mix = 25%)
                preset["effects"] = .object(effects)
                root["preset"] = .object(preset)
                onlyOffDelay = .object(root)
            }

            let importTask = Task {
                await rig.bridge.call("import_preset", args: ["preset": onlyOffDelay], client: "claude-code")
            }
            try await rig.until("import_preset dialog opens") { rig.store.agentPrompt != nil }
            // Fail all type-99 FX parameter writes so post2's bypassed parameter writes fail while its model/off succeed.
            rig.gate.fail(99, 50)
            rig.store.answerAgentPrompt(true)

            let imported = try await importTask.value.get()
            rig.gate.open()
            XCTAssertEqual(imported["applied"], false, "Must not report applied:true when bypassed FX param writes failed: \(imported)")
            let failed = imported["failed"]?.arrayValue?.compactMap(\.stringValue) ?? []
            XCTAssertTrue(failed.contains { $0.contains("Post FX 2") }, "Expected Post FX 2 param failure: \(failed)")

            // Immediately re-export: post2 must be marked unread:true with NO params (never exporting failed values as known!).
            let reexported = try await rig.call("export_current_preset", ["include_expression": false]).get()
            let post2 = try XCTUnwrap(reexported["preset"]?["preset"]?["effects"]?["post2"])
            XCTAssertEqual(post2["on"], false)
            XCTAssertEqual(post2["unread"], true, "Failed bypassed FX writes must re-export as unread:true, got: \(post2)")
            XCTAssertNil(post2["params"], "Failed bypassed FX writes must NOT re-export failed param values as known: \(post2)")
        }
    }

    /// An unread cab tone is listed as skipped; it is neither sent nor a difference, so the import counts as verified.
    func testImportPresetSkipsUnreadCabTone() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 10
            await rig.pedal.mutate { $0.cabLevelDb = -9; $0.cabHighPassHz = 150; $0.cabLowPassHz = 6000 }
            guard case .object(var root) = try formatExampleJSON("hand-written.nano-preset.json"),
                  case .object(var preset)? = root["preset"], case .object(var cab)? = preset["cab"] else { return XCTFail("example") }
            cab["level"] = ["value": .number(0), "unit": "dB"]
            cab["highPass"] = ["value": .number(20), "unit": "Hz"]
            cab["lowPass"] = ["value": .number(20000), "unit": "Hz"]
            cab["x-toneUnread"] = .bool(true)
            preset["cab"] = .object(cab); root["preset"] = .object(preset)
            let json = JSONValue.object(root)

            let before = await rig.sent()
            let task = Task { await rig.bridge.call("import_preset", args: ["preset": json], client: "claude-code") }
            try await rig.until("import_preset dialog opens") { rig.store.agentPrompt != nil }
            rig.store.answerAgentPrompt(true)
            let result = try await task.value.get()

            let writes = await rig.cabToneWrites(since: before)
            XCTAssertEqual(writes, [])
            XCTAssertEqual(result["diffs"]?.arrayValue, [], "\(result)")
            XCTAssertEqual(result["verified"], true, "\(result)")
            let skipped = result["skipped"]?.arrayValue?.compactMap(\.stringValue) ?? []
            XCTAssertTrue(skipped.contains { $0.contains("Cab level and filters were unread") }, "\(skipped)")
        }
    }
}
