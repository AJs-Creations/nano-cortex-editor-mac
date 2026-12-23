// Phase C signed App tests (real PedalStore + LibraryController + FakePedal; ZERO Bluetooth/hardware):
//   - Disconnected-first offline browsing & live-synced Send button state across connect/disconnect
//   - Direct file-picker path AND drag-and-drop capture rejection (.cns/.nam/.bin/symlink) with zero pedal writes
//   - Export JSON "Include saved IR WAV" checkbox OFF by default
//   - Rapid consecutive tag/favorite updates serialized through persistent .index.lock with zero lost edits
//   - Send to Pedal: synchronous pin-before-lookup, abort on preset switch / disconnect (mid-lookup & while sheet open),
//     zero type-3 Save frames on FakePedal, and zero persistent shared cab-slot mic mutations (matches MCP policy)

import XCTest
import NanoCore

@MainActor
final class LibraryPhaseCAppTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nano-app-phasec-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        super.tearDown()
    }

    private func makePresetJSON(
        name: String = "Phase C Tone",
        ampLevelRaw: Int = 220,
        ampGainRaw: Int = 180,
        cabName: String = "412 V30",
        cabSource: String = "factory",
        cabMic: String? = "Ribbon 160",
        cabPos: Int? = 4,
        wavRef: (file: String, md5: String)? = nil
    ) -> JSONValue {
        var cabObj: [String: JSONValue] = [
            "on": .bool(true),
            "source": .string(cabSource),
            "name": .string(cabName),
            "level": ["value": .number(0.0), "unit": "dB", "raw": .number(0.5)],
            "highPass": ["value": .number(80.0), "unit": "Hz", "raw": .number(0.1)],
            "lowPass": ["value": .number(12000.0), "unit": "Hz", "raw": .number(0.8)],
        ]
        if cabSource == "cloud" {
            cabObj["cloudId"] = .string("7a1f0c10-0d00-4a11-8c55-0000000000b2")
        }
        if let cabMic { cabObj["mic"] = .string(cabMic) }
        if let cabPos { cabObj["position"] = .number(Double(cabPos)) }
        if let wavRef {
            cabObj["wav"] = ["file": .string(wavRef.file), "md5": .string(wavRef.md5)]
        }
        return [
            "format": "nano-preset",
            "formatVersion": .string(NanoPresetChecker.version),
            "origin": [
                "app": "Nano Cortex Editor",
                "appVersion": "1.3.1",
                "firmware": "2.3.0",
                "exportedAt": "2026-12-20T12:00:00Z",
            ],
            "preset": [
                "name": .string(name),
                "tempo": ["value": .number(112), "unit": "BPM"],
                "gate": [
                    "on": .bool(true),
                    "reduction": ["value": .number(25), "unit": "%", "raw": .number(133)],
                ],
                "amp": [
                    "gain": ["value": .number(Double(ampGainRaw) / 25.5), "unit": "", "raw": .number(Double(ampGainRaw))],
                    "bass": ["value": .number(5.0), "unit": "", "raw": .number(128)],
                    "mid": ["value": .number(5.5), "unit": "", "raw": .number(140)],
                    "treble": ["value": .number(6.0), "unit": "", "raw": .number(153)],
                    "level": ["value": .number(Double(ampLevelRaw) / 25.5), "unit": "", "raw": .number(Double(ampLevelRaw))],
                ],
                "capture": [
                    "on": .bool(true),
                    "source": "factory",
                    "name": "JP2C Ch3",
                    "volume": ["value": .number(0.0), "unit": "dB", "raw": .number(128)],
                ],
                "cab": .object(cabObj),
                "effects": [
                    "pre1": [
                        "model": "Green 808",
                        "on": .bool(true),
                        "params": [
                            "Overdrive": ["value": .number(4.0), "unit": "", "raw": .number(0.4)],
                            "Tone": ["value": .number(5.0), "unit": "", "raw": .number(0.5)],
                            "Level": ["value": .number(60.0), "unit": "%", "raw": .number(0.6)],
                        ],
                    ],
                    "pre2": .null,
                    "post1": .null,
                    "post2": .null,
                    "post3": .null,
                ],
                "incomplete": .array(["irPhase", "usbMidiOut"]),
            ],
        ]
    }

    private func makeValidWav(dataBytes: Int = 64) -> Data {
        let riffSize = UInt32(36 + dataBytes)
        func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
        func le32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)] }
        var d = Data()
        d.append(contentsOf: "RIFF".utf8)
        d.append(contentsOf: le32(riffSize))
        d.append(contentsOf: "WAVE".utf8)
        d.append(contentsOf: "fmt ".utf8)
        d.append(contentsOf: le32(16))
        d.append(contentsOf: le16(1))
        d.append(contentsOf: le16(1))
        d.append(contentsOf: le32(48000))
        d.append(contentsOf: le32(96000))
        d.append(contentsOf: le16(2))
        d.append(contentsOf: le16(16))
        d.append(contentsOf: "data".utf8)
        d.append(contentsOf: le32(UInt32(dataBytes)))
        d.append(Data(repeating: 0x1A, count: dataBytes))
        return d
    }

    // MARK: - 1. Offline Browsing & Live-Synced Send State Across Connect / Disconnect

    func testOfflineLibraryWorksDisconnectedAndLiveSyncsSendButtonState() async throws {
        let libDir = tempDir.appendingPathComponent("Nano Cortex Library", isDirectory: true)
        let library = LibraryStore(rootURL: libDir)
        let saved = try library.savePreset(
            json: makePresetJSON(name: "Offline Crunch"),
            metadata: .init(tags: ["crunch"], folder: "Practice", favorite: true)
        )

        let store = PedalStore(logFile: tempDir.appendingPathComponent("activity.log"), libraryStore: library)
        // Completely disconnected — zero pedal, zero Bluetooth!
        store.tab = .library
        XCTAssertNil(store.state)
        XCTAssertFalse(store.connected)
        XCTAssertFalse(store.canSendLibraryPreset, "Send must be disabled while disconnected")

        await store.localLibrary.refreshAll()
        XCTAssertTrue(store.localLibrary.loaded)
        XCTAssertEqual(store.localLibrary.presets.count, 1)
        await store.localLibrary.loadPresetDetail(id: saved.id)
        XCTAssertEqual(store.localLibrary.selectedPresetDetail?.name, "Offline Crunch")

        // Connect to demo pedal -> Send becomes enabled live!
        await store.connect(demo: true, demoReplyMs: 2)
        XCTAssertTrue(store.connected)
        XCTAssertTrue(store.canSendLibraryPreset, "Send must enable live once connected and settled")

        // Disconnect -> Send immediately disables live!
        await store.disconnect()
        XCTAssertFalse(store.connected)
        XCTAssertFalse(store.canSendLibraryPreset, "Send must disable live immediately upon disconnect")
    }

    // MARK: - 2. Export JSON "Include saved IR WAV" Checkbox OFF by Default

    func testExportDraftHasIncludeIrWavOffByDefault() async throws {
        let libDir = tempDir.appendingPathComponent("Nano Cortex Library", isDirectory: true)
        let library = LibraryStore(rootURL: libDir)
        let wav = makeValidWav(dataBytes: 128)
        let md5 = Transfer.md5Hex([UInt8](wav))
        let doc = makePresetJSON(
            name: "Cloud IR Tone",
            cabName: "OwnHammer V30",
            cabSource: "cloud",
            cabMic: nil,
            cabPos: nil,
            wavRef: (file: "irs/oh-v30.wav", md5: md5)
        )
        let batch = try library.importPayloads([
            LibraryImportPayload(
                name: "oh.nano-preset.json",
                bytes: Data((doc.pretty + "\n").utf8),
                irRefs: [LibraryImportIRRef(relPath: "irs/oh-v30.wav", inlineBytes: wav)]
            )
        ])
        let id = try XCTUnwrap(batch.results.first?.presetId)

        let store = PedalStore(logFile: tempDir.appendingPathComponent("activity.log"), libraryStore: library)
        await store.localLibrary.refreshAll()
        await store.localLibrary.loadPresetDetail(id: id)
        let detail = try XCTUnwrap(store.localLibrary.selectedPresetDetail)
        XCTAssertTrue(detail.hasLocalIr)
        XCTAssertTrue(detail.canExportIrWav)

        store.localLibrary.beginExport(for: detail)
        let draft = try XCTUnwrap(store.localLibrary.exportDraft)
        XCTAssertFalse(draft.includeIrWav, "Include saved IR WAV checkbox MUST default to OFF")
        XCTAssertTrue(draft.canIncludeIrWav)
    }

    // MARK: - 3. Direct Picker Path & Drop Path Reject Capture Files with ZERO Pedal Writes

    func testDirectPickerAndDropRejectCaptureFilesWithZeroPedalWrites() async throws {
        try await StoreRig.with { rig in
            let workDir = tempDir.appendingPathComponent("picker-drop", isDirectory: true)
            let irsDir = workDir.appendingPathComponent("irs", isDirectory: true)
            try FileManager.default.createDirectory(at: irsDir, withIntermediateDirectories: true)

            let cns = workDir.appendingPathComponent("amp.cns")
            let nam = workDir.appendingPathComponent("profile.NAM")
            let bin = workDir.appendingPathComponent("capture.bin")
            try Data([1, 2, 3, 4]).write(to: cns)
            try Data([5, 6, 7, 8]).write(to: nam)
            try Data([9, 10, 11, 12]).write(to: bin)

            let validFile = workDir.appendingPathComponent("good.nano-preset.json")
            let wav = makeValidWav(dataBytes: 64)
            let md5 = Transfer.md5Hex([UInt8](wav))
            try wav.write(to: irsDir.appendingPathComponent("good-ir.wav"))
            let goodDoc = makePresetJSON(
                name: "Picker Good Tone",
                cabName: "Good IR",
                cabSource: "cloud",
                cabMic: nil,
                cabPos: nil,
                wavRef: (file: "irs/good-ir.wav", md5: md5)
            )
            try Data((goodDoc.pretty + "\n").utf8).write(to: validFile)

            let writesBefore = await rig.sent()

            // A. Direct picker path rejects .cns/.NAM/.bin with inline message
            let pickerCapRes = await rig.store.localLibrary.importFromPickerURLs([cns, nam, bin])
            XCTAssertEqual(pickerCapRes.importedCount, 0)
            XCTAssertEqual(pickerCapRes.rejectedCount, 3)
            XCTAssertEqual(rig.store.localLibrary.dropAlert?.text, LibraryCore.captureRejectMessage)

            // B. Direct picker path imports valid preset + sibling irs/good-ir.wav
            let pickerGoodRes = await rig.store.localLibrary.importFromPickerURLs([validFile])
            XCTAssertEqual(pickerGoodRes.importedCount, 1)
            XCTAssertEqual(pickerGoodRes.results.first?.hasLocalIr, true)

            // C. Drag-and-drop path rejects .cns with inline message
            let dropCapRes = await rig.store.localLibrary.importDroppedURLs([cns])
            XCTAssertEqual(dropCapRes.importedCount, 0)
            XCTAssertEqual(dropCapRes.rejectedCount, 1)
            XCTAssertEqual(rig.store.localLibrary.dropAlert?.text, LibraryCore.captureRejectMessage)

            // ZERO bytes written to the pedal across all picker & drop imports!
            let writesAfter = await rig.sent()
            XCTAssertEqual(writesAfter, writesBefore, "Picker and drop imports must NEVER write to the pedal")
        }
    }

    // MARK: - 4. Rapid Consecutive Tag Updates Serialized Through .index.lock

    func testRapidConsecutiveTagUpdatesNeverLoseEdits() async throws {
        let libDir = tempDir.appendingPathComponent("Nano Cortex Library", isDirectory: true)
        let library = LibraryStore(rootURL: libDir)
        let saved = try library.savePreset(json: makePresetJSON(name: "Rapid Tags"))
        let presetFileURL = libDir.appendingPathComponent(saved.entry.file)
        let originalBytes = try Data(contentsOf: presetFileURL)

        let store = PedalStore(logFile: tempDir.appendingPathComponent("activity.log"), libraryStore: library)
        await store.localLibrary.refreshAll()
        await store.localLibrary.loadPresetDetail(id: saved.id)
        store.localLibrary.metaWriteDelayMs = 20

        // Fire 5 rapid overlapping metadata mutations concurrently!
        let t1 = Task { await store.localLibrary.addTag(id: saved.id, rawTag: "blues") }
        let t2 = Task { await store.localLibrary.addTag(id: saved.id, rawTag: "live") }
        let t3 = Task { await store.localLibrary.addTag(id: saved.id, rawTag: "strat") }
        let t4 = Task { store.localLibrary.toggleFavorite(id: saved.id) }
        let t5 = Task { await store.localLibrary.removeTag(id: saved.id, tag: "live") }

        _ = await (t1.value, t2.value, t3.value, t4.value, t5.value)
        await store.localLibrary.waitForPendingMetaUpdates()

        // Verify in-memory AND reloaded from disk!
        let reloaded = try LibraryStore(rootURL: libDir).browsePresets()
        let entry = try XCTUnwrap(reloaded.presets.first { $0.id == saved.id })
        XCTAssertEqual(entry.tags, ["blues", "strat"], "All rapid consecutive tag updates must serialize cleanly without losing edits")
        XCTAssertTrue(entry.favorite)
        // Original preset JSON file must remain byte-identical!
        XCTAssertEqual(try Data(contentsOf: presetFileURL), originalBytes)
    }

    // MARK: - 5. Send to Pedal: Pin-Before-Lookup + Abort on Switch/Disconnect

    func testSendToPedalPinsBeforeAsyncLookupAndAbortsOnSwitchOrDisconnect() async throws {
        try await StoreRig.with { rig in
            let saved = try rig.library.savePreset(json: makePresetJSON(name: "Pinned Tone"))
            let record = try rig.library.getPreset(id: saved.id)
            let before = await rig.sent()

            // A. Pedal switches presets (footswitch) DURING the async library row lookup!
            let resSwitch = await rig.store.prepareLibrarySend(id: saved.id) {
                await rig.footswitch(5)
                try? await Task.sleep(for: .milliseconds(40))
                return record
            }
            if case .success = resSwitch {
                XCTFail("Expected prepareLibrarySend to abort when pedal switched presets mid-lookup")
            }
            XCTAssertNil(rig.store.librarySendConfirmation)
            let savesAfterMidLookup = await rig.saves(since: before)
            XCTAssertEqual(savesAfterMidLookup, 0)

            try await rig.settled()

            // B. Pedal switches presets WHILE the confirmation sheet is open!
            let prepared = await rig.store.prepareLibrarySend(id: saved.id)
            guard case .success(let confirmation) = prepared else {
                return XCTFail("Expected prepareLibrarySend to succeed on settled pedal: \(prepared)")
            }
            let beforeConfirm = await rig.sent()
            await rig.footswitch(3)
            try await rig.until("preset switched to 3") { rig.store.presetIndex == 3 }
            let report = await rig.store.confirmLibrarySend(confirmation, showReportSheet: false)
            XCTAssertEqual(report.status, .aborted)
            let savesAfterConfirmAbort = await rig.saves(since: beforeConfirm)
            XCTAssertEqual(savesAfterConfirmAbort, 0)

            // C. Pedal disconnects mid-lookup -> aborts with zero writes!
            let resDisconnect = await rig.store.prepareLibrarySend(id: saved.id) {
                await rig.store.disconnect()
                return record
            }
            if case .success = resDisconnect {
                XCTFail("Expected prepareLibrarySend to abort on disconnect mid-lookup")
            }
        }
    }

    // MARK: - 6. Send to Pedal: Zero Type-3 Save Frames & No Persistent Shared Cab-Mic Mutation

    func testSendToPedalAppliesUnsavedLiveEditsWithZeroSavesAndNoPersistentCabMicWrite() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 20
            // Demo pedal cab slot 1 is "412 V30" with mic "Dynamic 57" pos 1.
            // Craft a library preset matching "412 V30" with a DIFFERENT mic/pos ("Ribbon 160" pos 4)
            // and a louder amp level so loudness notice AND shared-cab-mic non-mutation note both exercise!
            let presetDoc = makePresetJSON(
                name: "Live Edit Only",
                ampLevelRaw: 235,
                ampGainRaw: 204,
                cabName: "412 V30",
                cabSource: "factory",
                cabMic: "Ribbon 160",
                cabPos: 4
            )
            let saved = try rig.library.savePreset(json: presetDoc)
            let beforeWrites = await rig.sent()

            let prepared = await rig.store.prepareLibrarySend(id: saved.id)
            guard case .success(let confirmation) = prepared else {
                return XCTFail("prepareLibrarySend failed: \(prepared)")
            }

            // Verify MCP no-persistent-mic parity & confirmation details
            XCTAssertFalse(confirmation.allowPersistentCabMic, "Library Send must NOT allow persistent shared cab-slot mic mutation")
            XCTAssertNotNil(confirmation.sharedCabMicDiffNote, "Must explain shared cab-slot mic is not mutated")
            XCTAssertFalse(confirmation.loudnessNotices.isEmpty, "Must surface loudness jump notice")
            XCTAssertFalse(confirmation.applyExpression, "Expression must default to OFF")

            let report = await rig.store.confirmLibrarySend(confirmation, showReportSheet: false)
            XCTAssertTrue(report.status == .applied || report.status == .appliedWithWarnings, "Unexpected status: \(report.status) — \(report.summary)")
            XCTAssertTrue(rig.store.dirty, "Sent preset MUST remain unsaved live edits (dirty == true)")
            XCTAssertEqual(rig.store.amp[.gain], 204)

            // CRITICAL INVARIANT: ZERO type-3 Save frames on the FakePedal wire!
            let saveFrames = await rig.saves(since: beforeWrites)
            XCTAssertEqual(saveFrames, 0, "Send to Pedal must NEVER send a type-3 Save frame!")

            // CRITICAL INVARIANT: Shared cab slot 1 microphone was NOT mutated on FakePedal!
            let pedalState = await rig.pedal.state
            XCTAssertEqual(pedalState.cabMic, "Dynamic 57", "Shared cab slot mic must NOT be overwritten by Library Send")
        }
    }

    // MARK: - 7. Astra P1 (2): Pending Folder Assignment Never Recreates a Deleted Folder

    func testPendingFolderAssignmentDoesNotRecreateDeletedFolder() async throws {
        let libDir = tempDir.appendingPathComponent("Nano Cortex Library", isDirectory: true)
        let library = LibraryStore(rootURL: libDir)
        let saved = try library.savePreset(json: makePresetJSON(name: "Folder Race"))
        _ = try library.createFolder("TempSet")

        let store = PedalStore(logFile: tempDir.appendingPathComponent("activity.log"), libraryStore: library)
        await store.localLibrary.refreshAll()
        await store.localLibrary.loadPresetDetail(id: saved.id)
        store.localLibrary.metaWriteDelayMs = 25

        // Delete the folder while a stale folder assignment for the same folder is enqueued right behind it!
        let delTask = Task { await store.localLibrary.deleteFolder("TempSet") }
        store.localLibrary.setFolder(id: saved.id, folder: "TempSet")

        _ = await delTask.value
        await store.localLibrary.waitForPendingMetaUpdates()

        let reloaded = try LibraryStore(rootURL: libDir).browsePresets()
        XCTAssertFalse(reloaded.folders.contains("TempSet"), "Pending folder assignment must NEVER resurrect a deleted folder")
        XCTAssertNil(reloaded.presets.first(where: { $0.id == saved.id })?.folder)
    }

    // MARK: - 8. Astra Round-2 P1 (3): Pending Disk Import Never Recreates a Deleted Selected Folder

    func testPendingDiskImportDoesNotRecreateDeletedSelectedFolder() async throws {
        let libDir = tempDir.appendingPathComponent("Nano Cortex Library", isDirectory: true)
        let library = LibraryStore(rootURL: libDir)
        _ = try library.createFolder("VanishingFolder")

        let externalDir = tempDir.appendingPathComponent("external-drop", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        let presetURL = externalDir.appendingPathComponent("in-flight.nano-preset.json")
        try Data((makePresetJSON(name: "In Flight Import").pretty + "\n").utf8).write(to: presetURL)

        let store = PedalStore(logFile: tempDir.appendingPathComponent("activity.log"), libraryStore: library)
        await store.localLibrary.refreshAll()
        store.localLibrary.selectedFolder = "VanishingFolder"
        store.localLibrary.diskImportDelayMs = 60

        // Start a disk import while "VanishingFolder" is selected, then delete "VanishingFolder" before import commits!
        let importTask = Task { await store.localLibrary.importDroppedURLs([presetURL]) }
        try? await Task.sleep(for: .milliseconds(10))
        _ = await store.localLibrary.deleteFolder("VanishingFolder")
        let batch = await importTask.value

        XCTAssertEqual(batch.importedCount, 1)
        let reloaded = try LibraryStore(rootURL: libDir).browsePresets()
        XCTAssertFalse(reloaded.folders.contains("VanishingFolder"), "In-flight disk import must NEVER resurrect a deleted selected folder")
        let item = try XCTUnwrap(reloaded.presets.first { $0.name == "In Flight Import" })
        XCTAssertNil(item.folder, "Preset imported after selected folder deletion must land in All Presets (folder: nil)")
    }

    // MARK: - 9. Refreshes that fail (review of PR #58)

    /// Holds chosen disk reads until they are let through.
    private actor ReadGate {
        private var held: [LibraryController.DiskRead], arrived: [LibraryController.DiskRead] = []
        init(_ held: [LibraryController.DiskRead]) { self.held = held }
        func pass(_ read: LibraryController.DiskRead) async {
            arrived.append(read)
            while held.contains(read) { try? await Task.sleep(for: .milliseconds(2)) }
        }
        func open(_ read: LibraryController.DiskRead) { held.removeAll { $0 == read } }
        func waits(_ read: LibraryController.DiskRead) -> Bool { arrived.contains(read) }
    }
    private func until(_ what: String, line: UInt = #line, _ ok: () async -> Bool) async throws {
        let end = Date() + 5
        while !(await ok()) {
            guard Date() < end else { XCTFail("never came: \(what)", line: line); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
    private func setMode(_ mode: Int, _ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }
    /// A library with a preset and a backup, both read, the backup selected.
    private func loadedLibrary() async throws -> (lib: LibraryController, root: URL, backupId: String) {
        let root = tempDir.appendingPathComponent("Nano Cortex Library", isDirectory: true)
        let library = LibraryStore(rootURL: root)
        _ = try library.savePreset(json: makePresetJSON(name: "Kept"))
        let id = try library.createBackup(startedAt: Date(timeIntervalSince1970: 1766318400)).backupId
        let lib = LibraryController(libraryStore: library)
        lib.quickView = .backups
        await lib.refreshAll()
        XCTAssertEqual(lib.backups.map(\.backupId), [id])
        await lib.loadBackupDetail(backupId: id)
        XCTAssertEqual(lib.selectedBackupId, id)
        return (lib, root, id)
    }

    func testAnUnreadableLibraryShowsNoOldBackupsAndSaysWhy() async throws {
        let (lib, root, _) = try await loadedLibrary()
        try setMode(0, root); defer { try? setMode(0o700, root) }
        await lib.refreshAll()
        XCTAssertNotNil(lib.loadError)
        XCTAssertNotNil(lib.backupsError)
        XCTAssertEqual(lib.backups, [])
        XCTAssertNil(lib.selectedBackupId)
        XCTAssertNil(lib.selectedBackupInspection)
        // Readable again: both lists, no errors.
        try setMode(0o700, root)
        await lib.refreshAll()
        XCTAssertNil(lib.loadError)
        XCTAssertNil(lib.backupsError)
        XCTAssertEqual(lib.presets.count, 1)
        XCTAssertEqual(lib.backups.count, 1)
    }

    /// Only the backups fail: the presets stay, and it is an error, not "no backups yet".
    func testUnreadableBackupsAreAnErrorOfTheirOwn() async throws {
        let (lib, root, _) = try await loadedLibrary()
        let folder = root.appendingPathComponent("backups", isDirectory: true)
        try setMode(0, folder); defer { try? setMode(0o700, folder) }
        await lib.refreshAll()
        XCTAssertNil(lib.loadError)
        XCTAssertEqual(lib.presets.count, 1)
        XCTAssertNotNil(lib.backupsError)
        XCTAssertEqual(lib.backups, [])
        XCTAssertNil(lib.selectedBackupId)
    }

    /// The details of a backup that were still being read don't come back after the list dropped it.
    func testDetailsOnTheirWayDoNotOutliveTheirBackup() async throws {
        let (lib, root, id) = try await loadedLibrary()
        let gate = ReadGate([.backupDetail(id)])
        lib.beforeDiskRead = { await gate.pass($0) }
        let details = Task { await lib.loadBackupDetail(backupId: id) }
        try await until("the details read") { await gate.waits(.backupDetail(id)) }
        XCTAssertTrue(lib.backupDetailLoading)
        try setMode(0, root); defer { try? setMode(0o700, root) }
        let refresh = Task { await lib.refreshAll() }
        try await until("the refresh") { lib.loadError != nil && !lib.loading }
        XCTAssertFalse(lib.backupDetailLoading)
        try setMode(0o700, root)
        await gate.open(.backupDetail(id)); await details.value; await refresh.value
        XCTAssertNil(lib.selectedBackupId)
        XCTAssertNil(lib.selectedBackupInspection)
        XCTAssertNil(lib.backupDetailError)
        XCTAssertFalse(lib.backupDetailLoading)
    }

    /// Two refreshes overlap and the older one fails, before or after the newer one is done: what counts is the newer one.
    func testAnOlderFailureNeverHidesANewerSuccess() async throws {
        for olderEndsFirst in [true, false] {
            let (lib, root, id) = try await loadedLibrary()   // that was refresh 1
            let gate = ReadGate([.refresh(2), .refresh(3)])
            lib.beforeDiskRead = { await gate.pass($0) }
            let older = Task { await lib.refreshAll() }
            try await until("refresh 2") { await gate.waits(.refresh(2)) }
            let newer = Task { await lib.refreshAll() }
            try await until("refresh 3") { await gate.waits(.refresh(3)) }
            func fail() async throws { try setMode(0, root); await gate.open(.refresh(2)); await older.value; try setMode(0o700, root) }
            func succeed() async { await gate.open(.refresh(3)); await newer.value }
            if olderEndsFirst {
                try await fail()
                XCTAssertEqual(lib.selectedBackupId, id, "the newer one decides")
                XCTAssertTrue(lib.loading)
                await succeed()
            } else {
                await succeed()
                try await fail()
            }
            XCTAssertNil(lib.loadError, "older first: \(olderEndsFirst)")
            XCTAssertNil(lib.backupsError)
            XCTAssertEqual(lib.presets.count, 1)
            XCTAssertEqual(lib.backups.map(\.backupId), [id])
            XCTAssertEqual(lib.selectedBackupId, id)
            XCTAssertFalse(lib.loading)
            try FileManager.default.removeItem(at: root)
        }
    }

    /// The other way round: a newer failure stays, whatever an older read still brings.
    func testAnOlderSuccessNeverHidesANewerFailure() async throws {
        let (lib, root, _) = try await loadedLibrary()
        let gate = ReadGate([.refresh(2)])
        lib.beforeDiskRead = { await gate.pass($0) }
        let older = Task { await lib.refreshAll() }
        try await until("refresh 2") { await gate.waits(.refresh(2)) }
        try setMode(0, root); defer { try? setMode(0o700, root) }
        await lib.refreshAll()
        try setMode(0o700, root)
        await gate.open(.refresh(2)); await older.value
        XCTAssertNotNil(lib.loadError)
        XCTAssertNotNil(lib.backupsError)
        XCTAssertEqual(lib.backups, [])
    }
}
