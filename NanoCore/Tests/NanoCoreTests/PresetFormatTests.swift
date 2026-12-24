// Shared nano-preset / nano-backup format tests:
// - Bundled schema/effects parity with repo-root format/
// - All cases in format/tests/cases.json (every case, exact codes + paths)
// - Hostile inputs, Windows reserved WAV names, 1000-finding stop limit
// - Export JSON schema validity, filename sanitization, import planning,
//   Electron example cross-compatibility, and read-back verification.

import XCTest
@testable import NanoCore

final class PresetFormatTests: XCTestCase {
    private static let repoRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static let formatDir: URL = repoRoot.appending(path: "format")

    private func loadFormatFile(_ relative: String) throws -> Data {
        try Data(contentsOf: Self.formatDir.appending(path: relative))
    }

    // MARK: - Bundled resources parity

    func testBundledResourcesMatchRepoFormatDirectory() throws {
        for name in ["preset.schema.json", "backup.schema.json", "effects.json"] {
            let repoData = try loadFormatFile(name)
            let stem = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            let bundledURL = try XCTUnwrap(Bundle.module.url(forResource: stem, withExtension: ext, subdirectory: "format"))
            let bundledData = try Data(contentsOf: bundledURL)
            XCTAssertEqual(bundledData, repoData, "Bundled \(name) must match repo-root format/\(name) byte-for-byte")
        }
    }

    // MARK: - Shared format/tests/cases.json

    func testAllSharedFormatCases() throws {
        let casesData = try loadFormatFile("tests/cases.json")
        let casesJSON = try JSONValue.parse(casesData)
        let cases = try XCTUnwrap(casesJSON.arrayValue)
        XCTAssertGreaterThanOrEqual(cases.count, 122)

        let checker = NanoPresetChecker.shared
        let key: (PresetFormatFinding) -> String = { "\($0.code) \($0.path)" }

        for entry in cases {
            let file = try XCTUnwrap(entry["file"]?.stringValue)
            var bytes = try Data(contentsOf: Self.formatDir.appending(path: "tests").appending(path: file))
            if let pad = entry["padToBytes"]?.intValue, pad > bytes.count {
                bytes.append(Data(repeating: 0x20, count: pad - bytes.count))
            }

            let wantErrors = (entry["errors"]?.arrayValue ?? []).map {
                "\($0["code"]?.stringValue ?? "") \($0["path"]?.stringValue ?? "")"
            }.sorted()
            let wantWarnings = (entry["warnings"]?.arrayValue ?? []).map {
                "\($0["code"]?.stringValue ?? "") \($0["path"]?.stringValue ?? "")"
            }.sorted()
            let stops = entry["stops"]?.boolValue == true

            let r = checker.check(bytes)
            let gotErrors = r.errors.map(key).sorted()
            let gotWarnings = r.warnings.map(key).sorted()

            if stops {
                let expectedStop = try XCTUnwrap(wantErrors.first)
                XCTAssertTrue(gotErrors.contains(expectedStop), "\(file): expected stop error \(expectedStop), got \(gotErrors)")
                XCTAssertEqual(r.errors.count + r.warnings.count, NanoPresetChecker.maxFindings + 1, "\(file): total findings count")
                XCTAssertFalse(r.ok, "\(file): must not be ok when stopped")
                continue
            }

            XCTAssertEqual(gotErrors, wantErrors, "\(file): errors mismatch")
            XCTAssertEqual(gotWarnings, wantWarnings, "\(file): warnings mismatch")
            XCTAssertEqual(r.ok, wantErrors.isEmpty, "\(file): ok flag mismatch")
            for f in r.errors + r.warnings {
                XCTAssertGreaterThan(f.message.count, 10, "\(file): finding message too short for \(f.code)")
            }
        }
    }

    func testHostileInputsAndLimits() throws {
        let checker = NanoPresetChecker.shared
        let handText = try String(contentsOf: Self.formatDir.appending(path: "examples/hand-written.nano-preset.json"), encoding: .utf8)

        // Size limit
        let big = Data(repeating: 0x20, count: 5 * 1024 * 1024)
        XCTAssertEqual(checker.check(big).errors.map(\.code), ["file.tooLarge"])

        // 1000 findings ok, 1001 stops
        let fields1000 = (0..<1000).map { "\"n\($0)\":1," }.joined()
        let r1000 = checker.check(handText.replacingOccurrences(of: "{", with: "{\(fields1000)", options: [], range: handText.range(of: "{")))
        XCTAssertTrue(r1000.ok)
        XCTAssertEqual(r1000.errors.count + r1000.warnings.count, 1000)

        let fields1001 = (0..<1001).map { "\"n\($0)\":1," }.joined()
        let r1001 = checker.check(handText.replacingOccurrences(of: "{", with: "{\(fields1001)", options: [], range: handText.range(of: "{")))
        XCTAssertFalse(r1001.ok)
        XCTAssertEqual(r1001.errors.count + r1001.warnings.count, 1001)
        XCTAssertEqual(r1001.errors.last?.code, "file.tooManyProblems")

        // Windows reserved device names in WAV paths
        let reserved = ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$", "CLOCK$", "COM1", "COM¹", "LPT9", "LPT³"]
        for name in reserved {
            for candidate in ["\(name).wav", "\(name.lowercased()) .wav", "irs/\(name) .abc/x.wav"] {
                XCTAssertFalse(NanoPresetChecker.isSafeWavPath(candidate), "Reserved WAV path must be rejected: \(candidate)")
            }
        }
        XCTAssertTrue(NanoPresetChecker.isSafeWavPath("irs/Open Back 112.wav"))
        XCTAssertFalse(NanoPresetChecker.isSafeWavPath("../escape.wav"))
        XCTAssertFalse(NanoPresetChecker.isSafeWavPath("/abs/path.wav"))
    }

    // MARK: - Format versions (format/FORMAT.md, "Versions")

    /// `text` with its formatVersion replaced by the JSON text `version` (nil: the field is left out).
    private func withVersion(_ version: JSONValue?, _ file: String) throws -> Data {
        guard case .object(var root) = try JSONValue.parse(loadFormatFile(file)) else { throw CocoaError(.fileReadCorruptFile) }
        root["formatVersion"] = version
        return Data(JSONValue.object(root).pretty.utf8)
    }

    func testReadsEveryOnePointXAndTheFirstDraftOnly() throws {
        XCTAssertEqual(NanoPresetChecker.version, "1.0")
        let checker = NanoPresetChecker.shared
        for file in ["examples/hand-written.nano-preset.json", "examples/whole-pedal.nano-backup.json"] {
            let plain = checker.check(try withVersion("1.0", file)).warnings
            for quiet in ["1.0", "1.0-draft.1"] {
                let r = checker.check(try withVersion(.string(quiet), file))
                XCTAssertTrue(r.ok, "\(quiet) in \(file): \(r.errors)")
                XCTAssertEqual(r.warnings, plain, "\(quiet) in \(file) must be read without a warning about it")
                XCTAssertFalse(r.warnings.contains { $0.code == "format.newer" })
            }
            for newer in ["1.1", "1.2", "1.9", "1.10", "1.100", "1.99999999999999999999999"] {
                let r = checker.check(try withVersion(.string(newer), file))
                XCTAssertTrue(r.ok, "\(newer) in \(file): \(r.errors)")
                XCTAssertEqual(r.warnings.filter { $0.code == "format.newer" }.map(\.path), ["formatVersion"], "\(newer) in \(file)")
            }
            let refused: [JSONValue?] = [
                "1.0\n", "1.0\r", "1.0\r\n", "1.1\n", "1.1\r", "1.1\r\n", "1.0-draft.1\n", "1.0-draft.1\r\n",
                "1.0\u{85}", "1.0\u{2028}", "1.0\u{0}", "1.0 ", " 1.0", "\n1.0",
                "1.01", "1.00", "1.0.0", "1.1.0", "1.", "1", "", "x1.0", "v1.0", "1.-1", "1.+1", "1.1\u{301}", "1.\u{0661}", "\u{FF11}.0",
                "1.0-draft.2", "1.0-draft.99", "1.0-draft.10", "1.0-draft", "1.1-draft.1", "0.9", "2.0", "2.1", "10.0", "11.0",
                .number(1), .number(1.1), .bool(true), .null, .array(["1.0"]), .object([:]), nil,
            ]
            for version in refused {
                let r = checker.check(try withVersion(version, file))
                let shown = "\(version?.compact ?? "no version") in \(file)"
                XCTAssertFalse(r.ok, shown)
                XCTAssertEqual(r.errors.map { "\($0.code) \($0.path)" }, ["format.version formatVersion"], shown)
                XCTAssertTrue(r.warnings.isEmpty, shown)
            }
        }
    }

    /// The schema refuses the same versions as the check; its pattern has no "$", which NSRegularExpression also lets
    /// match before a last line break.
    func testSchemaVersionPatternAgreesWithTheCheck() throws {
        let schema = try JSONValue.parse(loadFormatFile("preset.schema.json"))
        let pattern = try XCTUnwrap(schema["$defs"]?["formatVersion"]?["pattern"]?.stringValue)
        XCTAssertFalse(pattern.contains("$"))
        let re = try NSRegularExpression(pattern: pattern)
        let versions = ["1.0", "1.0-draft.1", "1.1", "1.10", "1.01", "1.0.0", "1.0-draft.2", "1.0-draft.99", "1.1-draft.1", "2.0", "", "1.", "x1.0"]
        let endings = ["", "\n", "\r", "\r\n", "\u{85}", "\u{2028}", " "]
        for version in versions.flatMap({ v in endings.map { v + $0 } }) {
            let bySchema = re.firstMatch(in: version, range: NSRange(version.startIndex..., in: version)) != nil
            let byCheck = NanoPresetChecker.shared.check(try withVersion(.string(version), "examples/hand-written.nano-preset.json")).ok
            XCTAssertEqual(byCheck, bySchema, version.debugDescription)
        }
    }

    func testExportAndBackupAreWrittenAsOnePointZero() throws {
        let snap = PresetExportSnapshot(
            presetName: "Version",
            state: StateDump.parse(StateEncoder.dump(DemoState.demo(), withLists: false)),
            blocks: [:],
            cab: .init(on: false, slot: 0, fromLibrary: false, name: "", mic: nil, position: nil, levelDb: -12, highPassHz: 120, lowPassHz: 5000, toneKnown: false),
            tempo: 120,
            expression: nil
        )
        XCTAssertEqual(try JSONValue.parse(PresetExporter.export(snap).get().data)["formatVersion"], "1.0")
        let backup = BackupPlan.buildDocument(appVersion: nil, firmware: nil, exportedAt: Date(), pedal: BackupPedalData(), entries: [:])
        XCTAssertEqual(try JSONValue.parse(backup.data)["formatVersion"], "1.0")
    }

    func testHostileFlatArrayIsNonQuadratic() {
        // 40,000 elements (~80 KB, well under the 256 KB preset limit).
        // Quadratic CoW array copying stalls for many seconds; O(N) completes in milliseconds.
        let body = "[" + Array(repeating: "0", count: 40_000).joined(separator: ",") + "]"
        let data = Data(body.utf8)
        let start = Date()
        let r = NanoPresetChecker.shared.check(data)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertFalse(r.ok)
        XCTAssertEqual(r.errors.first?.code, "format.unknown")
        XCTAssertLessThan(elapsed, 0.5, "Flat array parsing took \(elapsed)s — appears quadratic")
    }

    /// Round 2 P1-5: Huge rejected key followed by thousands of numeric children must NOT copy the huge key per child.
    func testHostileHugeKeyWithNumericChildrenIsLinearTime() {
        let hugeKey = String(repeating: "a", count: 80_000)
        let numbers = Array(repeating: "0", count: 25_000).joined(separator: ",")
        let body = "{\"format\":\"nano-preset\",\"formatVersion\":\"1.0\",\"\(hugeKey)\":[\(numbers)]}"
        let data = Data(body.utf8)
        XCTAssertLessThan(data.count, NanoPresetChecker.maxBytesPreset)

        let start = Date()
        let r = NanoPresetChecker.shared.check(data)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertFalse(r.ok)
        XCTAssertEqual(r.errors.map(\.code), ["file.longKey"])
        XCTAssertLessThan(elapsed, 0.5, "Huge key + numeric children took \(elapsed)s — copying rejected key into child paths")
    }

    /// Round 2 P1-3: Partial read-back replies (absent cab mic/position, truncated FX parameter array) must NOT pass silently.
    func testVerificationFlagsAbsentCabMicPosAndShortFXArray() throws {
        let handData = try loadFormatFile("examples/hand-written.nano-preset.json")
        var demo = DemoState.demo()
        demo.captureNames[4] = "Plexi 1959 SLP"
        let env = PresetImportEnvironment(captureSlotNames: demo.captureNames, cabSlotNames: demo.irNames, firmware: "2.3.0")
        guard case .valid(let plan) = PresetImportPlanner.plan(data: handData, environment: env) else {
            return XCTFail("hand-written should plan")
        }

        var actualState = demo
        actualState.amp = plan.ampRaw
        actualState.captureSlot = 5
        actualState.captureVolumeRaw = plan.captureVolumeRaw
        actualState.cabSlot = 1
        actualState.gateOn = plan.gateOn
        actualState.gateReduction = plan.gateReductionRaw - 108
        actualState.fxModel[.pre1] = Models.pre1.first { $0.name == "Green 808" }!.id
        actualState.fxOn = [.pre1: true, .pre2: false, .post1: false, .post2: false, .post3: false]
        var dump = StateDump.parse(StateEncoder.dump(actualState, withLists: false))
        dump.irFullName = "412 V30" // omit "/mic/pos"

        // Cab reply without mic or position, and truncated FX array (only 1 float of Green 808's 3 params).
        let partialCab = CabSettings(libraryIndex: 0, name: "412 V30", mic: nil, position: nil, levelDb: 0, highPassHz: 80, lowPassHz: 9000)
        let result = PresetImportVerification.verify(
            plan: plan,
            actual: PresetImportReadback(state: dump, cab: partialCab, activeFXWireFloats: [.pre1: [0.2]], tempo: 120, expression: nil),
            verifyCabMic: false
        )
        XCTAssertTrue(result.unverified.contains { $0.lowercased().contains("microphone") }, "Absent cab mic must be flagged: \(result.unverified)")
        XCTAssertTrue(result.unverified.contains { $0.lowercased().contains("position") }, "Absent cab position must be flagged: \(result.unverified)")
        XCTAssertTrue(result.unverified.contains { $0.contains("Tone") && $0.lowercased().contains("truncated") }, "Truncated FX param array must flag missing Tone: \(result.unverified)")
        XCTAssertTrue(result.unverified.contains { $0.contains("Level") && $0.lowercased().contains("truncated") }, "Truncated FX param array must flag missing Level: \(result.unverified)")
    }

    func testExportReportsFractionalGateRoundingAndPreservesUnreadBypassedCab() throws {
        var demo = DemoState.demo()
        demo.gateFraction = 0.3 // raw = 76.5 (fractional, outside 108..208)
        let dump = StateDump.parse(StateEncoder.dump(demo, withLists: false))
        let snap = PresetExportSnapshot(
            presetName: "Fractional Gate",
            state: dump,
            blocks: [:],
            cab: .init(on: false, slot: 0, fromLibrary: false, name: "", mic: nil, position: nil, levelDb: -12, highPassHz: 120, lowPassHz: 5000, toneKnown: false),
            tempo: 120,
            expression: nil
        )
        let output = try PresetExporter.export(snap).get()
        XCTAssertTrue(output.warnings.contains { $0.contains("76.5") && $0.contains("77") }, "Expected fractional gate rounding warning: \(output.warnings)")
        XCTAssertTrue(output.warnings.contains { $0.lowercased().contains("cab is bypassed") && $0.lowercased().contains("unread") }, "Expected unread bypassed cab warning: \(output.warnings)")

        let checked = NanoPresetChecker.shared.check(output.data)
        XCTAssertTrue(checked.ok, "Exported JSON must still be valid: \(checked.errors)")
        XCTAssertEqual(checked.data?["preset"]?["gate"]?["reduction"]?["raw"]?.intValue, 77)
        // Unknown bypassed cab tone must NOT fabricate raw device values and MUST mark x-toneUnread so reimport preserves pedal cab tone!
        XCTAssertNil(checked.data?["preset"]?["cab"]?["level"]?["raw"])
        XCTAssertNil(checked.data?["preset"]?["cab"]?["highPass"]?["raw"])
        XCTAssertNil(checked.data?["preset"]?["cab"]?["lowPass"]?["raw"])
        XCTAssertEqual(checked.data?["preset"]?["cab"]?["x-toneUnread"]?.boolValue, true)

        // Round-trip into planner: applyCabTone must be false so reimport does NOT overwrite pedal cab tone with placeholder defaults!
        let env = PresetImportEnvironment(captureSlotNames: demo.captureNames, cabSlotNames: demo.irNames, firmware: "2.3.0")
        guard case .valid(let plan) = PresetImportPlanner.plan(data: output.data, environment: env) else {
            return XCTFail("Expected exported preset to plan")
        }
        XCTAssertFalse(plan.applyCabTone, "Reimporting unread bypassed cab must NOT apply placeholder cab tone")
    }

    /// Round 2 P1-4: Lossy exports (unreported gate value, or active cab with unread tone) must be refused instead of inventing values.
    func testExportRefusesUnreportedGateAndUnreadActiveCab() {
        let demo = DemoState.demo()
        var dump = StateDump.parse(StateEncoder.dump(demo, withLists: false))

        // 1. Active cab with unread tone -> refused
        let unreadCabSnap = PresetExportSnapshot(
            presetName: "Unread Active Cab",
            state: dump,
            blocks: [:],
            cab: .init(on: true, slot: 1, fromLibrary: false, name: "412 V30", mic: "Dynamic 57", position: 3, levelDb: 0, highPassHz: 20, lowPassHz: 20000, toneKnown: false),
            tempo: 120,
            expression: nil
        )
        XCTAssertEqual(PresetExporter.export(unreadCabSnap), .failure(.unreadActiveCab))

        // 2. Unreported gate value -> refused
        dump.gate = GateReduction(value: nil)
        let unreportedGateSnap = PresetExportSnapshot(
            presetName: "Missing Gate",
            state: dump,
            blocks: [:],
            cab: .init(on: true, slot: 1, fromLibrary: false, name: "412 V30", mic: "Dynamic 57", position: 3, levelDb: 0, highPassHz: 20, lowPassHz: 20000, toneKnown: true),
            tempo: 120,
            expression: nil
        )
        XCTAssertEqual(PresetExporter.export(unreportedGateSnap), .failure(.unreportedGate))

        // 3. Active effect whose parameters were not read live -> refused
        dump = StateDump.parse(StateEncoder.dump(demo, withLists: false))
        let green808 = Models.pre1.first { $0.name == "Green 808" }!
        let unreadActive = FXSlotState(model: green808, on: true, preset: dump.presetIndex)
        XCTAssertFalse(unreadActive.valuesKnown(preset: dump.presetIndex))
        let unreadActiveSnap = PresetExportSnapshot(
            presetName: "Unread Active FX",
            state: dump,
            blocks: [.pre1: unreadActive],
            cab: .init(on: true, slot: 1, fromLibrary: false, name: "412 V30", mic: "Dynamic 57", position: 3, levelDb: 0, highPassHz: 20, lowPassHz: 20000, toneKnown: true),
            tempo: 120,
            expression: nil
        )
        XCTAssertEqual(PresetExporter.export(unreadActiveSnap), .failure(.unreadActiveEffect(slot: .pre1, name: "Green 808")))

        // 4. Undecodable unknown effect ID -> refused instead of silently turning into null
        let undecodableFX = FXSlotState(model: nil, on: true, unknownId: "ZZZZ")
        let undecodableSnap = PresetExportSnapshot(
            presetName: "Bad Unknown FX",
            state: dump,
            blocks: [.post1: undecodableFX],
            cab: .init(on: true, slot: 1, fromLibrary: false, name: "412 V30", mic: "Dynamic 57", position: 3, levelDb: 0, highPassHz: 20, lowPassHz: 20000, toneKnown: true),
            tempo: 120,
            expression: nil
        )
        XCTAssertEqual(PresetExporter.export(undecodableSnap), .failure(.undecodableEffect(slot: .post1, rawId: "ZZZZ")))
    }

    func testSessionPresetGenerationDropsWritesEvenAfterNewPresetStateArrives() async throws {
        let pedal = FakePedal(state: .demo(), remembersPresets: true)
        let session = Session(transport: pedal)
        _ = try await session.connect()
        let genBefore = await session.currentPresetGeneration

        // Footswitch switches to preset 5 and its new state is read (clearing presetUnread).
        await pedal.pressFootswitch(to: 5)
        try await Task.sleep(for: .milliseconds(30))
        _ = try await session.requestState()
        let genAfter = await session.currentPresetGeneration
        XCTAssertNotEqual(genBefore, genAfter)

        let beforeWrites = await pedal.writes.count
        let sent = await session.setAmp(.gain, 200, expectedGeneration: genBefore)
        XCTAssertFalse(sent, "Write carrying stale presetGeneration must be dropped even after new state arrives")
        let afterWrites = await pedal.writes.count
        XCTAssertEqual(afterWrites, beforeWrites, "Stale generation write must never reach transport.write")
        let st = await pedal.state
        XCTAssertEqual(st.presetIndex, 5)
        XCTAssertFalse(st.dirty)
        XCTAssertEqual(st.amp[.gain], 65)
        await session.disconnect()
    }

    /// Round 3 P1-2: Planner reuses an already-checked `PresetFormatCheckResult` directly without re-parsing raw JSON.
    func testPlannerReusesPrecheckedResultWithoutReparsingRawData() throws {
        let handData = try loadFormatFile("examples/hand-written.nano-preset.json")
        let precheck = NanoPresetChecker.shared.check(handData)
        XCTAssertTrue(precheck.ok)

        var demo = DemoState.demo()
        demo.captureNames[4] = "Plexi 1959 SLP"
        let env = PresetImportEnvironment(captureSlotNames: demo.captureNames, cabSlotNames: demo.irNames, firmware: "2.3.0")

        let fromChecked = PresetImportPlanner.plan(checked: precheck, environment: env)
        let fromData = PresetImportPlanner.plan(data: handData, environment: env)
        XCTAssertEqual(fromChecked, fromData, "plan(checked:) must produce identical results to plan(data:) without reparsing")

        // Also verifies invalid & backup prechecked results are rejected directly.
        let invalidResult = PresetFormatCheckResult(
            ok: false, kind: nil, data: nil,
            errors: [PresetFormatFinding(code: "file.notJson", path: "", message: "Not JSON")],
            warnings: []
        )
        if case .invalid(let summary, let errors) = PresetImportPlanner.plan(checked: invalidResult, environment: env) {
            XCTAssertEqual(summary, "Not JSON")
            XCTAssertEqual(errors.map(\.code), ["file.notJson"])
        } else {
            XCTFail("Expected invalid plan result for failed precheck")
        }
    }

    // MARK: - Filename sanitization

    func testSuggestedFileNameSanitization() {
        XCTAssertEqual(PresetFileName.suggested(for: "Blues Club"), "Blues Club.nano-preset.json")
        XCTAssertEqual(PresetFileName.suggested(for: "AC/DC: High*Voltage?"), "AC-DC- High-Voltage-.nano-preset.json")
        XCTAssertEqual(PresetFileName.suggested(for: "  ...  "), "preset.nano-preset.json")
        XCTAssertEqual(PresetFileName.suggested(for: "CON"), "preset.nano-preset.json")
        XCTAssertEqual(PresetFileName.suggested(for: "Empty"), "Empty.nano-preset.json")
    }

    // MARK: - Export schema validity & round-trip

    func testExportProducesValidSchemaAndRoundTrips() throws {
        var demo = DemoState.demo()
        demo.presetIndex = 2
        demo.amp = [.gain: 150, .bass: 115, .mid: 140, .treble: 153, .level: 133]
        demo.captureSlot = 3
        demo.captureVolumeRaw = 120
        demo.cabSlot = 1
        demo.cabMic = "Ribbon 160"
        demo.cabPosition = 4
        demo.cabLevelDb = -1.5
        demo.cabHighPassHz = 80
        demo.cabLowPassHz = 8000
        demo.gateOn = true
        demo.gateReduction = 20
        demo.tempo = 96.5

        let dump = StateDump.parse(StateEncoder.dump(demo, withLists: false))
        let lib = Library.parse(StateEncoder.library(demo))

        // Active effect (live-read), bypassed effect (live-known), bypassed effect (cached/unread), and empty slots
        let green808 = try XCTUnwrap(Models.pre1.first { $0.name == "Green 808" })
        var pre1 = FXSlotState(model: green808, on: true, preset: 2)
        pre1.applyRead([0.3, 0.5, 0.6], preset: 2)

        let hall = try XCTUnwrap(Models.post3.first { $0.name == "Hall" })
        var post3 = FXSlotState(model: hall, on: false, preset: 2)
        // Cached/saved values are display-only (valuesKnown == false) -> must export as unread: true with no params!
        let cachedApplied = post3.applySaved(FXSavedValues.Entry(model: hall.name, floats: hall.defaultWireFloats, savedAt: Date()), preset: 2)
        XCTAssertTrue(cachedApplied)
        XCTAssertFalse(post3.valuesKnown(preset: 2))

        let delay = try XCTUnwrap(Models.post2.first { $0.name == "Analog Delay" })
        var post2 = FXSlotState(model: delay, on: false, preset: 2)
        post2.applyRead(delay.defaultWireFloats, preset: 2) // explicitly known even though bypassed
        XCTAssertTrue(post2.valuesKnown(preset: 2))

        let expr = ExpressionAssignments(
            ranges: [.gain: .init(inverted: false, min: 64, max: 191), .level: .init(inverted: true, min: 10, max: 200)],
            bypasses: [.pre1: .heelToe(inverted: false, delayMs: 600), .post2: .toggle(inverted: true, latch: true)]
        )

        let snap = PresetExportSnapshot(
            presetName: "Empty",   // A user preset literally named "Empty" must keep its name!
            state: dump,
            blocks: [.pre1: pre1, .pre2: FXSlotState(model: nil, on: false), .post1: FXSlotState(model: nil, on: false), .post2: post2, .post3: post3],
            cab: .init(on: true, slot: 1, fromLibrary: false, name: "412 V30", mic: "Ribbon 160", position: 4, levelDb: -1.5, highPassHz: 80, lowPassHz: 8000, toneKnown: true),
            tempo: 96.5,
            expression: expr,
            library: lib,
            appVersion: "1.3.1",
            exportedAt: Date(timeIntervalSince1970: 1_797_595_200)
        )

        let jsonText = try PresetExporter.exportJSON(snap)
        XCTAssertFalse(jsonText.contains("NP00"), "Must never export serial number")
        XCTAssertEqual(try JSONValue.parse(Data(jsonText.utf8))["origin"]?["appVersion"]?.stringValue, "1.3.1")
        var unnamed = snap
        unnamed.appVersion = nil
        let unnamedText = try PresetExporter.exportJSON(unnamed)
        XCTAssertEqual(try JSONValue.parse(Data(unnamedText.utf8))["origin"]?["appVersion"], .null, "No version is null, never a made-up number")
        XCTAssertTrue(NanoPresetChecker.shared.check(unnamedText).ok)
        XCTAssertFalse(jsonText.contains("Demo pedal"), "Must never export pedal name")
        XCTAssertTrue(jsonText.contains("\"captureVolume\""), "Expression .level must serialize as captureVolume")

        let checked = NanoPresetChecker.shared.check(jsonText)
        XCTAssertTrue(checked.ok, "Exported JSON must pass schema & meaning checks: \(checked.errors)")
        XCTAssertEqual(checked.kind, .preset)
        // Only warning expected is effect.defaults for the unread bypassed post3
        XCTAssertEqual(checked.warnings.map(\.code), ["effect.defaults"])
        XCTAssertEqual(checked.warnings.map(\.path), ["preset.effects.post3"])

        let root = try XCTUnwrap(checked.data)
        XCTAssertEqual(root["preset"]?["name"]?.stringValue, "Empty")
        XCTAssertEqual(root["preset"]?["cab"]?["mic"]?.stringValue, "Ribbon 160")
        XCTAssertEqual(root["preset"]?["cab"]?["position"]?.intValue, 4)
        XCTAssertEqual(root["preset"]?["effects"]?["post3"]?["unread"]?.boolValue, true)
        XCTAssertNil(root["preset"]?["effects"]?["post3"]?["params"])
        XCTAssertNotNil(root["preset"]?["effects"]?["post2"]?["params"])

        // Round-trip into PresetImportPlanner
        let env = PresetImportEnvironment(
            captureSlotNames: demo.captureNames,
            cabSlotNames: demo.irNames,
            library: lib,
            currentCabMic: "Dynamic 57",
            currentCabPosition: 1,
            firmware: "2.3.0"
        )
        guard case .valid(let plan) = PresetImportPlanner.plan(data: Data(jsonText.utf8), environment: env) else {
            return XCTFail("Exported preset failed to plan")
        }
        XCTAssertEqual(plan.presetName, "Empty")
        XCTAssertEqual(plan.ampRaw[.gain], 150)
        XCTAssertEqual(plan.capture, .selectSlot(slot: 3, name: demo.captureNames[2]))
        XCTAssertEqual(plan.cab, .selectSlot(slot: 1, name: "412 V30", mic: "Ribbon 160", position: 4, isFactory: true))
        XCTAssertEqual(plan.expression, expr)
        if case .apply(let m, let on, let unread, _, _)? = plan.effects[.post2] {
            XCTAssertEqual(m.name, "Analog Delay")
            XCTAssertFalse(on)
            XCTAssertFalse(unread)
        } else {
            XCTFail("Expected bypassed post2 to be planned for full application")
        }
    }

    func testExportGateOutsideRangeUsesNullValueAndNoUnit() throws {
        var demo = DemoState.demo()
        demo.gateReduction = 82 - 108
        let dump = StateDump.parse(StateEncoder.dump(demo, withLists: false))
        let snap = PresetExportSnapshot(
            presetName: "Raw Gate",
            state: dump,
            blocks: [:],
            cab: .init(on: false, slot: 0, fromLibrary: false, name: "", mic: nil, position: nil, levelDb: 0, highPassHz: 20, lowPassHz: 20000, toneKnown: false),
            tempo: 120,
            expression: nil
        )
        let jsonText = try PresetExporter.exportJSON(snap)
        let checked = NanoPresetChecker.shared.check(jsonText)
        XCTAssertTrue(checked.ok, "Errors: \(checked.errors)")
        XCTAssertEqual(checked.warnings.map(\.code), ["value.rawOnly"])
        let gateRed = checked.data?["preset"]?["gate"]?["reduction"]
        XCTAssertEqual(gateRed?["value"], .null)
        XCTAssertNil(gateRed?["unit"])
        XCTAssertEqual(gateRed?["raw"]?.intValue, 82)
    }

    // MARK: - Cross-compatibility with Electron's example fixtures

    func testElectronExamplesPlanCleanlyAndWarnOnMissingCaptureOrCab() throws {
        let bluesData = try loadFormatFile("examples/blues-club.nano-preset.json")
        let demo = DemoState.demo()
        let envMissing = PresetImportEnvironment(
            captureSlotNames: demo.captureNames, // does NOT contain "Brit 2555 Rhy 12"
            cabSlotNames: demo.irNames,          // does NOT contain "412 Brit TV GB75Hz '69"
            library: Library.parse(StateEncoder.library(demo)),
            firmware: "2.3.0"
        )
        guard case .valid(let plan) = PresetImportPlanner.plan(data: bluesData, environment: envMissing) else {
            return XCTFail("blues-club example should validate")
        }
        // Must NOT blindly use slotHint 12 or cab slotHint 3 when the names do not match!
        if case .missing(let capName, _, _, _) = plan.capture {
            XCTAssertEqual(capName, "Brit 2555 Rhy 12")
        } else {
            XCTFail("Expected missing capture, got \(plan.capture)")
        }
        if case .missing(let cabName, _, _) = plan.cab {
            XCTAssertEqual(cabName, "412 Brit TV GB75Hz '69")
        } else {
            XCTFail("Expected missing cab, got \(plan.cab)")
        }
        XCTAssertTrue(plan.warnings.contains { $0.contains("Brit 2555 Rhy 12") })
        XCTAssertTrue(plan.warnings.contains { $0.contains("412 Brit TV GB75Hz '69") })
        // Switched-off post2 (Analog Delay) must still be planned with all its parameters!
        if case .apply(let model, let on, let unread, let wire, _)? = plan.effects[.post2] {
            XCTAssertEqual(model.name, "Analog Delay")
            XCTAssertFalse(on)
            XCTAssertFalse(unread)
            XCTAssertEqual(wire.count, model.params.count)
        } else {
            XCTFail("Expected switched-off post2 Analog Delay in blues-club")
        }

        // Now verify hand-written example with matching cab "412 V30" in slot 1 (even without slotHint)
        let handData = try loadFormatFile("examples/hand-written.nano-preset.json")
        guard case .valid(let handPlan) = PresetImportPlanner.plan(data: handData, environment: envMissing) else {
            return XCTFail("hand-written example should validate")
        }
        XCTAssertEqual(handPlan.cab, .selectSlot(slot: 1, name: "412 V30", mic: "Dynamic 57", position: 2, isFactory: true))
    }

    func testImportRejectsBackupAndInvalidFiles() throws {
        let backupData = try loadFormatFile("examples/whole-pedal.nano-backup.json")
        let env = PresetImportEnvironment(captureSlotNames: [], cabSlotNames: [])
        if case .invalid(let summary, _) = PresetImportPlanner.plan(data: backupData, environment: env) {
            XCTAssertTrue(summary.contains("nano-backup"))
        } else {
            XCTFail("Expected backup file to be rejected for single-preset import")
        }

        if case .invalid(let summary, let errors) = PresetImportPlanner.plan(data: Data("not json".utf8), environment: env) {
            XCTAssertFalse(summary.isEmpty)
            XCTAssertEqual(errors.first?.code, "file.notJson")
        } else {
            XCTFail("Expected invalid JSON rejection")
        }
    }

    func testVerificationDetectsMismatchesAndIgnoresBypassedParams() throws {
        let handData = try loadFormatFile("examples/hand-written.nano-preset.json")
        var demo = DemoState.demo()
        demo.captureNames[4] = "Plexi 1959 SLP"
        let env = PresetImportEnvironment(captureSlotNames: demo.captureNames, cabSlotNames: demo.irNames, firmware: "2.3.0")
        guard case .valid(let plan) = PresetImportPlanner.plan(data: handData, environment: env) else {
            return XCTFail("hand-written should plan")
        }

        // Construct readback with mismatched gain and cab mic/position
        var actualState = demo
        actualState.amp = plan.ampRaw
        actualState.amp[.gain] = 200 // mismatch
        actualState.captureSlot = 5
        actualState.captureVolumeRaw = plan.captureVolumeRaw
        actualState.cabSlot = 1
        actualState.cabMic = "Ribbon 160" // mismatch (expected Dynamic 57)
        actualState.cabPosition = 5       // mismatch (expected 2)
        actualState.gateOn = plan.gateOn
        actualState.gateReduction = plan.gateReductionRaw - 108
        actualState.fxModel[.pre1] = Models.pre1.first { $0.name == "Green 808" }!.id
        actualState.fxOn = [.pre1: true, .pre2: false, .post1: false, .post2: false, .post3: false]
        let dump = StateDump.parse(StateEncoder.dump(actualState, withLists: false))

        let mismatches = PresetImportVerification.compare(
            plan: plan,
            actual: PresetImportReadback(state: dump, cab: nil, activeFXWireFloats: [:], tempo: 120, expression: nil)
        )
        XCTAssertTrue(mismatches.contains { $0.field == "Amp gain" })
        XCTAssertTrue(mismatches.contains { $0.field == "Cab microphone" })
        XCTAssertTrue(mismatches.contains { $0.field == "Cab position" })
    }

    /// Astra P1-2: Omitted gate reduction and unverified bypassed cab tone must be flagged in `unverifiedReadbacks`
    /// (and mismatched bypassed cab tone flagged in `mismatches`), never silently passing verification.
    func testVerificationFlagsMissingGateReductionAndUnverifiedBypassedCabTone() throws {
        let offData = try loadFormatFile("tests/valid/everything-off.json")
        let demo = DemoState.demo()
        let env = PresetImportEnvironment(captureSlotNames: demo.captureNames, cabSlotNames: demo.irNames, firmware: "2.3.0")
        guard case .valid(let plan) = PresetImportPlanner.plan(data: offData, environment: env) else {
            return XCTFail("everything-off should plan")
        }
        XCTAssertTrue(plan.applyCabTone)

        var actualState = demo
        actualState.amp = plan.ampRaw
        actualState.captureSlot = 0
        actualState.captureVolumeRaw = plan.captureVolumeRaw
        actualState.cabSlot = 0
        actualState.gateOn = plan.gateOn
        actualState.fxOn = [.pre1: false, .pre2: false, .post1: false, .post2: false, .post3: false]
        var dump = StateDump.parse(StateEncoder.dump(actualState, withLists: false))
        dump.gate = GateReduction(value: nil) // omitted gate reduction in read-back

        let res = PresetImportVerification.verify(
            plan: plan,
            actual: PresetImportReadback(state: dump, cab: nil, activeFXWireFloats: [:], tempo: plan.tempoBpm, expression: nil),
            verifyCabMic: false
        )
        XCTAssertTrue(res.unverifiedReadbacks.contains { $0.lowercased().contains("gate reduction") },
                      "Missing gate reduction must be flagged in unverifiedReadbacks: \(res.unverifiedReadbacks)")
        XCTAssertTrue(res.unverifiedReadbacks.contains { $0.lowercased().contains("bypassed cab tone") },
                      "Unverified bypassed cab tone must be flagged in unverifiedReadbacks: \(res.unverifiedReadbacks)")

        // If bypassed cab tone IS reported back with wrong values, flag mismatches explicitly.
        dump.gate = GateReduction(raw: plan.gateReductionRaw)
        let wrongCab = CabSettings(libraryIndex: 0, name: "", mic: nil, position: nil, levelDb: -12.0, highPassHz: 20, lowPassHz: 20000)
        let mismatchRes = PresetImportVerification.verify(
            plan: plan,
            actual: PresetImportReadback(state: dump, cab: wrongCab, activeFXWireFloats: [:], tempo: plan.tempoBpm, expression: nil),
            verifyCabMic: false
        )
        XCTAssertTrue(mismatchRes.mismatches.contains { $0.field == "Cab level" }, "\(mismatchRes.mismatches)")
        XCTAssertTrue(mismatchRes.mismatches.contains { $0.field == "Cab high pass" }, "\(mismatchRes.mismatches)")
        XCTAssertTrue(mismatchRes.mismatches.contains { $0.field == "Cab low pass" }, "\(mismatchRes.mismatches)")
    }

    /// The planner's answer for the hand-written example (cab "412 V30") with changes to its `cab`; a nil removes the key.
    private func planHandWritten(cab changes: [String: JSONValue?]) throws -> PresetImportPlan {
        guard case .object(var root) = try JSONValue.parse(loadFormatFile("examples/hand-written.nano-preset.json")),
              case .object(var preset)? = root["preset"], case .object(var cab)? = preset["cab"] else { throw CancellationError() }
        for (key, value) in changes { cab[key] = value }
        preset["cab"] = .object(cab); root["preset"] = .object(preset)
        // Past the checker on purpose: it refuses a file without tone fields, and the planner must not make them up either.
        let checked = PresetFormatCheckResult(ok: true, kind: .preset, data: .object(root), errors: [], warnings: [])
        let demo = DemoState.demo()
        let env = PresetImportEnvironment(captureSlotNames: demo.captureNames, cabSlotNames: demo.irNames, firmware: "2.3.0")
        guard case .valid(let plan) = PresetImportPlanner.plan(checked: checked, environment: env) else { throw CancellationError() }
        return plan
    }

    func testUnreadOrAbsentCabToneIsNeverPlannedOrCompared() throws {
        let unread: [(String, [String: JSONValue?])] = [
            ("marked, on", ["x-toneUnread": .bool(true)]),
            ("marked, off", ["x-toneUnread": .bool(true), "on": .bool(false)]),
            ("marked, not on this pedal", ["x-toneUnread": .bool(true), "name": "Nowhere Cab"]),
            ("no level", ["level": .some(nil)]),
            ("null high pass", ["highPass": .null]),
            ("null low pass value", ["lowPass": ["value": .null, "unit": "Hz"]]),
        ]
        for (what, changes) in unread {
            let plan = try planHandWritten(cab: changes)
            XCTAssertFalse(plan.applyCabTone, what)
            XCTAssertEqual(plan.unapplied.filter { $0.contains("Cab level and filters were unread") }.count, 1, "\(what): \(plan.unapplied)")
        }
        for (what, changes) in [
            ("as written", [:]), ("marked false", ["x-toneUnread": .bool(false)]), ("off", ["on": .bool(false)]),
            ("raw only", ["level": ["raw": .number(0.5)]]),
        ] as [(String, [String: JSONValue?])] {
            XCTAssertTrue(try planHandWritten(cab: changes).applyCabTone, what)
        }

        // Read-back: another tone on the pedal, or none reported, is no difference and no gap.
        let plan = try planHandWritten(cab: ["x-toneUnread": .bool(true)])
        var demo = DemoState.demo(); demo.cabSlot = 1
        let state = StateDump.parse(StateEncoder.dump(demo, withLists: false))
        let own = CabSettings(libraryIndex: 0, name: "412 V30", mic: "Dynamic 57", position: 2, levelDb: -9, highPassHz: 150, lowPassHz: 6000)
        for cab in [own, nil] {
            let res = PresetImportVerification.verify(
                plan: plan,
                actual: PresetImportReadback(state: state, cab: cab, activeFXWireFloats: [:], tempo: plan.tempoBpm, expression: nil),
                verifyCabMic: false
            )
            XCTAssertFalse(res.mismatches.contains { ["Cab level", "Cab high pass", "Cab low pass"].contains($0.field) }, "\(res.mismatches)")
            XCTAssertFalse(res.unverifiedReadbacks.contains { $0.contains("tone") }, "\(res.unverifiedReadbacks)")
        }
    }
}
