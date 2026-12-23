// Phase C headless NanoCore tests:
//   - Offline browse, filter, multi-tag AND, sort, offline 8-stage signal chain & block inspection
//   - Local metadata persistence without mutating original .nano-preset.json
//   - Folder CRUD (keeping presets on delete), duplicate, soft-delete to .trash/
//   - Strict RIFF/WAVE chunk validation with exact valid RIFF lengths (non-audio, non-PCM/float, frame alignment)
//   - Referenced-only sibling WAV reading, shared WAV dedup, and 32 MiB cumulative WAV cap
//   - Non-destructive Export JSON (IR checkbox default OFF, sibling WAV collision safety & rollback on JSON fail)
//   - Verified SHA-256 backup digest gate (malformed digest, manifestInvalid, in_progress null-digest — incl. Extract All!)
//   - Case-insensitive & symlink-safe capture file guard (.cns, .nam, .bin, .aidata, raw weights)

import Foundation
import XCTest
@testable import NanoCore

final class LibraryPhaseCTests: XCTestCase {
    private var tempRoot: URL!
    private var store: LibraryStore!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nano-lib-phasec-\(UUID().uuidString)", isDirectory: true)
        store = LibraryStore(rootURL: tempRoot)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        store = nil
        tempRoot = nil
        super.tearDown()
    }

    // MARK: - Fixtures

    private func makePresetJSON(
        name: String = "Blues Club",
        tempo: Double = 96,
        captureName: String = "Brit 2555 Rhy 12",
        captureSource: String = "cloud",
        captureCloudId: String? = nil,
        cabName: String = "412 Brit TV GB75Hz '69",
        cabSource: String = "factory",
        cabCloudId: String? = nil,
        cabMic: String? = "Dynamic 57",
        cabPos: Int? = 3,
        wavRef: (file: String, md5: String)? = nil,
        pre1Model: String? = "Green 808",
        pre1On: Bool = true,
        post2Unread: Bool = false,
        post3UnknownId: Int? = nil,
        includeExpression: Bool = false
    ) -> JSONValue {
        let resolvedCapCloudId = captureCloudId ?? (captureSource == "cloud" ? "5d3e0c10-0d00-4a11-8c55-0000000000a5" : nil)
        let resolvedCabCloudId = cabCloudId ?? (cabSource == "cloud" ? "7a1f0c10-0d00-4a11-8c55-0000000000b2" : nil)

        var capObj: [String: JSONValue] = [
            "on": .bool(true),
            "source": .string(captureSource),
            "name": .string(captureName),
            "volume": ["value": .number(-1.5), "unit": "dB", "raw": .number(100)],
        ]
        if let cid = resolvedCapCloudId { capObj["cloudId"] = .string(cid) }

        var cabObj: [String: JSONValue] = [
            "on": .bool(true),
            "source": .string(cabSource),
            "name": .string(cabName),
            "level": ["value": .number(0.0), "unit": "dB", "raw": .number(0.5)],
            "highPass": ["value": .number(80.0), "unit": "Hz", "raw": .number(0.1)],
            "lowPass": ["value": .number(12000.0), "unit": "Hz", "raw": .number(0.8)],
        ]
        if let cid = resolvedCabCloudId { cabObj["cloudId"] = .string(cid) }
        if let cabMic { cabObj["mic"] = .string(cabMic) }
        if let cabPos { cabObj["position"] = .number(Double(cabPos)) }
        if let wavRef {
            cabObj["wav"] = ["file": .string(wavRef.file), "md5": .string(wavRef.md5)]
        }

        var effects: [String: JSONValue] = [
            "pre1": .null,
            "pre2": .null,
            "post1": .null,
            "post2": .null,
            "post3": .null,
        ]
        if let pre1Model {
            let params: [String: JSONValue] = pre1Model == "Chief OD1"
                ? [
                    "Gain": ["value": .number(5.0), "unit": "", "raw": .number(0.5)],
                    "Level": ["value": .number(70.0), "unit": "%", "raw": .number(0.7)],
                ]
                : [
                    "Overdrive": ["value": .number(4.5), "unit": "", "raw": .number(0.45)],
                    "Tone": ["value": .number(6.0), "unit": "", "raw": .number(0.6)],
                    "Level": ["value": .number(70.0), "unit": "%", "raw": .number(0.7)],
                ]
            effects["pre1"] = [
                "model": .string(pre1Model),
                "on": .bool(pre1On),
                "params": .object(params),
            ]
        }
        if post2Unread {
            effects["post2"] = [
                "model": .string("Tape Delay"),
                "on": .bool(false),
                "unread": .bool(true),
            ]
        }
        if let unknownId = post3UnknownId {
            effects["post3"] = [
                "id": .number(Double(unknownId)),
                "on": .bool(true),
                "unread": .bool(true),
            ]
        }

        var presetObj: [String: JSONValue] = [
            "name": .string(name),
            "tempo": ["value": .number(tempo), "unit": "BPM"],
            "gate": [
                "on": .bool(true),
                "reduction": ["value": .number(20), "unit": "%", "raw": .number(128)],
            ],
            "amp": [
                "gain": ["value": .number(5.9), "unit": "", "raw": .number(150)],
                "bass": ["value": .number(4.5), "unit": "", "raw": .number(115)],
                "mid": ["value": .number(5.5), "unit": "", "raw": .number(140)],
                "treble": ["value": .number(6.0), "unit": "", "raw": .number(153)],
                "level": ["value": .number(5.2), "unit": "", "raw": .number(133)],
            ],
            "capture": .object(capObj),
            "cab": .object(cabObj),
            "effects": .object(effects),
            "incomplete": .array(["irPhase", "usbMidiOut"]),
        ]
        if includeExpression {
            presetObj["expression"] = [
                "sweeps": .object([:]),
                "switches": .object([:]),
            ]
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
            "meta": [
                "author": "Test Player",
                "description": "Edge of breakup blues tone",
            ],
            "preset": .object(presetObj),
        ]
    }

    private func makeBackupData(usedSlots: [(Int, String)] = [(1, "Clean One"), (2, "Lead Two")]) throws -> Data {
        var presets: [JSONValue] = []
        let usedMap = Dictionary(uniqueKeysWithValues: usedSlots)
        for n in 1...64 {
            if let name = usedMap[n] {
                let pDoc = makePresetJSON(name: name, includeExpression: true)
                presets.append([
                    "number": .number(Double(n)),
                    "status": "ok",
                    "preset": pDoc["preset"]!,
                ])
            } else {
                presets.append([
                    "number": .number(Double(n)),
                    "status": "empty",
                    "preset": .null,
                ])
            }
        }
        let doc: JSONValue = [
            "format": "nano-backup",
            "formatVersion": .string(NanoPresetChecker.version),
            "origin": [
                "app": "Nano Cortex Editor",
                "appVersion": "1.3.1",
                "firmware": "2.3.0",
                "exportedAt": "2026-12-20T12:00:00Z",
            ],
            "complete": .bool(true),
            "pedal": [
                "footswitches": ["IA": .number(1), "IB": .number(2), "IIA": .null, "IIB": .null],
                "captureSlots": .array([]),
                "cabSlots": .array([]),
            ],
            "presets": .array(presets),
        ]
        return Data((doc.pretty + "\n").utf8)
    }

    /// Builds a genuine valid PCM/Float RIFF/WAVE file with exact RIFF chunk length.
    private func makeValidWav(
        audioFormat: UInt16 = 1,
        channels: UInt16 = 1,
        sampleRate: UInt32 = 48000,
        bitsPerSample: UInt16 = 16,
        dataBytes: Int = 64,
        fillByte: UInt8 = 0x11
    ) -> Data {
        let blockAlign = channels * (bitsPerSample / 8)
        let byteRate = sampleRate * UInt32(blockAlign)
        let riffSize = UInt32(36 + dataBytes)
        var d = Data()
        d.append(contentsOf: "RIFF".utf8)
        d.append(contentsOf: le32(riffSize))
        d.append(contentsOf: "WAVE".utf8)
        d.append(contentsOf: "fmt ".utf8)
        d.append(contentsOf: le32(16))
        d.append(contentsOf: le16(audioFormat))
        d.append(contentsOf: le16(channels))
        d.append(contentsOf: le32(sampleRate))
        d.append(contentsOf: le32(byteRate))
        d.append(contentsOf: le16(blockAlign))
        d.append(contentsOf: le16(bitsPerSample))
        d.append(contentsOf: "data".utf8)
        d.append(contentsOf: le32(UInt32(dataBytes)))
        d.append(Data(repeating: fillByte, count: dataBytes))
        return d
    }

    /// Builds a fake RIFF/WAVE payload with an EXACT valid RIFF length, carrying only a `JUNK` chunk (no `fmt `/`data`).
    private func makeNonAudioRiffWaveWithValidLength(payloadSize: Int = 64) -> Data {
        let riffSize = UInt32(4 + 8 + payloadSize) // "WAVE" + "JUNK" header + payload
        var d = Data()
        d.append(contentsOf: "RIFF".utf8)
        d.append(contentsOf: le32(riffSize))
        d.append(contentsOf: "WAVE".utf8)
        d.append(contentsOf: "JUNK".utf8)
        d.append(contentsOf: le32(UInt32(payloadSize)))
        d.append(Data(repeating: 0x42, count: payloadSize))
        return d
    }

    private func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
    private func le32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
    }

    // MARK: - 1. Offline Browsing, Filtering, Sorting & Signal Chain Inspection

    func testOfflineBrowseFilterSortAndTagMultiAND() throws {
        let p1 = try store.savePreset(
            json: makePresetJSON(name: "Blues Club", tempo: 96, captureSource: "cloud", cabSource: "factory", pre1Model: "Green 808"),
            metadata: .init(tags: ["blues", "live"], folder: "Live Set", notes: "Neck pickup", favorite: true)
        )
        let p2 = try store.savePreset(
            json: makePresetJSON(name: "Arena Lead", tempo: 140, captureSource: "factory", cabSource: "cloud", cabMic: nil, cabPos: nil, pre1Model: "Chief OD1"),
            metadata: .init(tags: ["live", "lead"], folder: "Studio", notes: "Bridge humbucker", favorite: false)
        )
        _ = try store.savePreset(
            json: makePresetJSON(name: "Ambient Clean", tempo: 72, captureSource: "pedal", cabSource: "factory", pre1Model: nil),
            metadata: .init(tags: ["clean"], folder: nil, notes: "Stereo delay", favorite: true)
        )

        let browse = try store.browsePresets()
        XCTAssertEqual(browse.presets.count, 3)
        XCTAssertEqual(browse.folders, ["Live Set", "Studio"])

        // Multi-tag AND filter: ["live", "blues"] matches ONLY Blues Club
        let andFiltered = LibraryCore.filterAndSort(browse.presets, options: .init(tags: ["live", "blues"]))
        XCTAssertEqual(andFiltered.map(\.id), [p1.id])

        // Favorites quick view
        let favs = LibraryCore.filterAndSort(browse.presets, options: .init(view: .favorites))
        XCTAssertEqual(favs.count, 2)

        // Capture source + effect model filter
        let capFactory = LibraryCore.filterAndSort(browse.presets, options: .init(captureSource: "factory", effectModel: "Chief OD1"))
        XCTAssertEqual(capFactory.map(\.id), [p2.id])

        // Text search hits notes, tags, capture, cab, effects
        let noteHit = LibraryCore.filterAndSort(browse.presets, options: .init(query: "humbucker"))
        XCTAssertEqual(noteHit.map(\.id), [p2.id])

        // Sort by tempo ascending
        let byTempo = LibraryCore.filterAndSort(browse.presets, options: .init(sort: .tempo))
        XCTAssertEqual(byTempo.map(\.name), ["Ambient Clean", "Blues Club", "Arena Lead"])

        // Sort by name
        let byName = LibraryCore.filterAndSort(browse.presets, options: .init(sort: .name))
        XCTAssertEqual(byName.map(\.name), ["Ambient Clean", "Arena Lead", "Blues Club"])
    }

    func testOfflineSignalChainAndBlockInspector() {
        let doc = makePresetJSON(
            name: "Inspect Me",
            captureCloudId: "5D3E0C10-0D00-4A11-8C55-0000000000A5",
            post2Unread: true,
            post3UnknownId: 999999
        )
        let docWithExp: JSONValue = {
            guard case .object(var r) = doc, case .object(var p) = r["preset"] else { return doc }
            p["expression"] = [
                "sweeps": ["amp.gain": ["min": .number(0.2), "max": .number(0.8)]],
                "switches": ["pre1.on": .bool(true)],
            ]
            r["preset"] = .object(p)
            return .object(r)
        }()
        let chain = LibraryCore.buildOfflineChain(presetDoc: docWithExp)
        XCTAssertEqual(chain.count, 8)
        XCTAssertEqual(chain.map(\.key), [.gate, .pre1, .pre2, .capture, .cab, .post1, .post2, .post3])
        XCTAssertEqual(chain[1].category, "Overdrive")
        XCTAssertTrue(chain[6].unread)
        XCTAssertTrue(chain[7].unknown)

        let cap = LibraryCore.inspectOfflineBlock(presetDoc: doc, stage: .capture)
        XCTAssertEqual(cap.cloudUUID, "5d3e0c10-0d00-4a11-8c55-0000000000a5")
        XCTAssertTrue(cap.rows.contains { $0.label == "Amp Gain" && $0.raw == "150" })

        let cab = LibraryCore.inspectOfflineBlock(presetDoc: doc, stage: .cab)
        XCTAssertTrue(cab.rows.contains { $0.label == "Microphone" && $0.value == "Dynamic 57" })
        XCTAssertTrue(cab.rows.contains { $0.label == "Mic Position" && $0.value == "3" })
        XCTAssertTrue(cab.rows.contains { $0.label == "Level" && $0.value != "Unread" && $0.raw != nil })
        XCTAssertTrue(cab.notes.isEmpty)

        // The placeholders of an unread cab tone are not shown as values.
        guard case .object(var root) = doc, case .object(var preset)? = root["preset"], case .object(var cabObj)? = preset["cab"] else { return XCTFail("cab") }
        cabObj["x-toneUnread"] = .bool(true)
        preset["cab"] = .object(cabObj); root["preset"] = .object(preset)
        let unreadCab = LibraryCore.inspectOfflineBlock(presetDoc: .object(root), stage: .cab)
        for label in ["Level", "High Pass", "Low Pass"] {
            let row = unreadCab.rows.first { $0.label == label }
            XCTAssertEqual(row?.value, "Unread", label)
            XCTAssertNil(row?.raw, label)
        }
        XCTAssertEqual(unreadCab.notes.count, 1)

        let post2 = LibraryCore.inspectOfflineBlock(presetDoc: doc, stage: .post2)
        XCTAssertTrue(post2.unread)
        XCTAssertTrue(post2.notes.first?.contains("switched-off") == true)

        let post3 = LibraryCore.inspectOfflineBlock(presetDoc: doc, stage: .post3)
        XCTAssertTrue(post3.unknown)
        XCTAssertTrue(post3.notes.first?.contains("newer firmware") == true)

        let exp = LibraryCore.countExpression(presetDoc: docWithExp)
        XCTAssertEqual(exp.sweeps, 1)
        XCTAssertEqual(exp.switches, 1)
        XCTAssertEqual(exp.total, 2)

        // Invalid UUID must never qualify for Open on Cortex Cloud
        XCTAssertNil(LibraryCore.normalizedCloudUUID("not-a-uuid"))
        XCTAssertNil(LibraryCore.normalizedCloudUUID("https://evil.example/5d3e0c10-0d00-4a11-8c55-0000000000a5"))
    }

    // MARK: - 2. Metadata Persistence Without Mutating JSON + Folder CRUD / Duplicate / Trash

    func testLocalMetadataPersistenceNeverMutatesPresetJSON() throws {
        let saved = try store.savePreset(json: makePresetJSON(name: "Immutable Tone"))
        let presetURL = tempRoot.appendingPathComponent(saved.entry.file)
        let bytesBefore = try Data(contentsOf: presetURL)

        _ = try store.createFolder("Gigging")
        _ = try store.updateMetadata(
            id: saved.id,
            tags: ["rock", "crunch"],
            folder: .some("Gigging"),
            notes: .some("Roll volume back to 7"),
            favorite: true
        )

        // Original .nano-preset.json MUST remain byte-identical!
        let bytesAfter = try Data(contentsOf: presetURL)
        XCTAssertEqual(bytesBefore, bytesAfter)

        // Reload through a fresh LibraryStore instance
        let reloaded = LibraryStore(rootURL: tempRoot)
        let browse = try reloaded.browsePresets()
        let item = try XCTUnwrap(browse.presets.first { $0.id == saved.id })
        XCTAssertTrue(item.favorite)
        XCTAssertEqual(item.folder, "Gigging")
        XCTAssertEqual(item.tags, ["rock", "crunch"])
        XCTAssertEqual(item.notes, "Roll volume back to 7")

        // Rename folder updates preset reference
        let renamed = try reloaded.renameFolder(from: "Gigging", to: "Main Stage")
        XCTAssertEqual(renamed.updatedCount, 1)
        XCTAssertEqual(try reloaded.browsePresets().presets.first?.folder, "Main Stage")

        // Delete folder keeps preset safely in All Presets
        let deletedFolder = try reloaded.deleteFolder("Main Stage")
        XCTAssertEqual(deletedFolder.clearedCount, 1)
        let afterFolderDel = try reloaded.browsePresets()
        XCTAssertEqual(afterFolderDel.presets.count, 1)
        XCTAssertNil(afterFolderDel.presets.first?.folder)
        XCTAssertTrue(afterFolderDel.folders.isEmpty)

        // Duplicate preserves tags/notes, resets favorite
        let dup = try reloaded.duplicatePreset(id: saved.id)
        XCTAssertNotEqual(dup.id, saved.id)
        XCTAssertEqual(dup.name, "Immutable Tone Copy")
        XCTAssertEqual(dup.item.tags, ["rock", "crunch"])
        XCTAssertFalse(dup.item.favorite)

        // Delete moves to .trash/
        let trashed = try reloaded.trashPreset(id: dup.id)
        XCTAssertTrue(trashed.trashedFile.hasPrefix(".trash/"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempRoot.appendingPathComponent(trashed.trashedFile).path))
        XCTAssertEqual(try reloaded.browsePresets().presets.count, 1)
    }

    // MARK: - 3. Strict RIFF/WAVE Chunk Validation (with EXACT valid RIFF length)

    func testWAVChunkRejectionWithValidRIFFLength() throws {
        // Valid PCM & IEEE float pass
        let validPcm = makeValidWav(audioFormat: 1, channels: 1, sampleRate: 48000, bitsPerSample: 16, dataBytes: 64)
        let validFloat = makeValidWav(audioFormat: 3, channels: 2, sampleRate: 48000, bitsPerSample: 32, dataBytes: 128)
        XCTAssertEqual(try LibraryStore.validateIrWav(validPcm).channels, 1)
        XCTAssertEqual(try LibraryStore.validateIrWav(validFloat).format, 3)

        // Non-audio payload with EXACT valid RIFF length (matching MD5!) must fail inside WAVCheck!
        let nonAudio = makeNonAudioRiffWaveWithValidLength(payloadSize: 64)
        XCTAssertThrowsError(try LibraryStore.validateIrWav(nonAudio))

        let nonAudioMd5 = Transfer.md5Hex([UInt8](nonAudio))
        let presetWithNonAudioWav = makePresetJSON(
            name: "Sneaky NonAudio",
            cabSource: "cloud", cabMic: nil, cabPos: nil,
            wavRef: (file: "irs/sneaky.wav", md5: nonAudioMd5)
        )
        let res1 = try store.importPayloads([
            LibraryImportPayload(
                name: "sneaky.nano-preset.json",
                bytes: Data((presetWithNonAudioWav.pretty + "\n").utf8),
                irRefs: [LibraryImportIRRef(relPath: "irs/sneaky.wav", inlineBytes: nonAudio)]
            )
        ])
        XCTAssertEqual(res1.importedCount, 0)
        XCTAssertEqual(res1.rejectedCount, 1)
        XCTAssertEqual(res1.results.first?.code, "wav.invalid")

        // Non-PCM/non-float WAV (ADPCM format 2) with EXACT valid RIFF length & matching MD5 must fail!
        let adpcmWav = makeValidWav(audioFormat: 2, channels: 1, sampleRate: 48000, bitsPerSample: 16, dataBytes: 64)
        XCTAssertThrowsError(try LibraryStore.validateIrWav(adpcmWav))
        let adpcmMd5 = Transfer.md5Hex([UInt8](adpcmWav))
        let presetWithAdpcm = makePresetJSON(
            name: "Sneaky ADPCM",
            cabSource: "cloud", cabMic: nil, cabPos: nil,
            wavRef: (file: "irs/adpcm.wav", md5: adpcmMd5)
        )
        let res2 = try store.importPayloads([
            LibraryImportPayload(
                name: "adpcm.nano-preset.json",
                bytes: Data((presetWithAdpcm.pretty + "\n").utf8),
                irRefs: [LibraryImportIRRef(relPath: "irs/adpcm.wav", inlineBytes: adpcmWav)]
            )
        ])
        XCTAssertEqual(res2.importedCount, 0)
        XCTAssertEqual(res2.rejectedCount, 1)
        XCTAssertEqual(res2.results.first?.code, "wav.invalid")

        // Unaligned sample frames (16-bit mono with 3 data bytes) with valid RIFF length must fail!
        let unaligned = makeValidWav(audioFormat: 1, channels: 1, sampleRate: 48000, bitsPerSample: 16, dataBytes: 3)
        XCTAssertThrowsError(try LibraryStore.validateIrWav(unaligned))

        // RIFF header size mismatch must fail!
        var badRiff = validPcm
        badRiff.append(Data(repeating: 0, count: 20))
        XCTAssertThrowsError(try LibraryStore.validateIrWav(badRiff))
    }

    // MARK: - 4. Referenced-only WAV Read, Shared Dedup & 32 MiB Cumulative Cap

    func testUnreferencedSiblingWAVsAreIgnored() throws {
        let dropDir = tempRoot.appendingPathComponent("drop-unref", isDirectory: true)
        let irsDir = dropDir.appendingPathComponent("irs", isDirectory: true)
        try FileManager.default.createDirectory(at: irsDir, withIntermediateDirectories: true)

        let presetData = Data((makePresetJSON(name: "No WAV Ref").pretty + "\n").utf8)
        try presetData.write(to: dropDir.appendingPathComponent("no-wav.nano-preset.json"))
        // Put a corrupt/oversize unreferenced WAV inside irs/ — must NOT be read or cause failure!
        try Data(repeating: 0xFF, count: 128).write(to: irsDir.appendingPathComponent("corrupt-unreferenced.wav"))

        let res = try store.importFromDiskURLs([dropDir])
        XCTAssertEqual(res.importedCount, 1)
        XCTAssertEqual(res.rejectedCount, 0)
        XCTAssertEqual(res.results.first?.hasLocalIr, false)
    }

    func testSharedWAVDeduplicationAnd32MiBCumulativeCap() throws {
        // Case A: 3 presets referencing the SAME 12 MiB WAV -> deduped to 12 MiB (< 32 MiB) -> all 3 succeed!
        let sharedDir = tempRoot.appendingPathComponent("drop-shared", isDirectory: true)
        let sharedIrs = sharedDir.appendingPathComponent("irs", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedIrs, withIntermediateDirectories: true)

        let twelveMiB = 12 * 1024 * 1024
        let sharedWav = makeValidWav(dataBytes: twelveMiB, fillByte: 0x22)
        let sharedMd5 = Transfer.md5Hex([UInt8](sharedWav))
        try sharedWav.write(to: sharedIrs.appendingPathComponent("shared.wav"))

        for i in 1...3 {
            let doc = makePresetJSON(
                name: "Shared IR \(i)",
                cabSource: "cloud", cabMic: nil, cabPos: nil,
                wavRef: (file: "irs/shared.wav", md5: sharedMd5)
            )
            try Data((doc.pretty + "\n").utf8).write(to: sharedDir.appendingPathComponent("p\(i).nano-preset.json"))
        }

        let sharedRes = try store.importFromDiskURLs([sharedDir])
        XCTAssertEqual(sharedRes.importedCount, 3)
        XCTAssertEqual(sharedRes.rejectedCount, 0)
        XCTAssertTrue(sharedRes.results.allSatisfy { $0.hasLocalIr })

        // Case B: 3 presets referencing 3 DIFFERENT 12 MiB WAVs (36 MiB > 32 MiB cap) -> 3rd hits wav.tooLarge!
        let overDir = tempRoot.appendingPathComponent("drop-overcap", isDirectory: true)
        let overIrs = overDir.appendingPathComponent("irs", isDirectory: true)
        try FileManager.default.createDirectory(at: overIrs, withIntermediateDirectories: true)

        for i in 1...3 {
            let wav = makeValidWav(dataBytes: twelveMiB, fillByte: UInt8(0x30 + i))
            let md5 = Transfer.md5Hex([UInt8](wav))
            try wav.write(to: overIrs.appendingPathComponent("distinct-\(i).wav"))
            let doc = makePresetJSON(
                name: "Distinct IR \(i)",
                cabSource: "cloud", cabMic: nil, cabPos: nil,
                wavRef: (file: "irs/distinct-\(i).wav", md5: md5)
            )
            try Data((doc.pretty + "\n").utf8).write(to: overDir.appendingPathComponent("d\(i).nano-preset.json"))
        }

        let overRes = try store.importFromDiskURLs([overDir])
        XCTAssertEqual(overRes.importedCount, 2)
        XCTAssertEqual(overRes.rejectedCount, 1)
        let rejected = try XCTUnwrap(overRes.results.first { $0.status == .rejected })
        XCTAssertEqual(rejected.code, "wav.tooLarge")
        XCTAssertTrue(rejected.error?.contains("32 MB") == true)

        // Case C: In-memory importPayloads enforces 32 MiB cap before validation/import!
        let w1 = makeValidWav(dataBytes: twelveMiB, fillByte: 0x51)
        let w2 = makeValidWav(dataBytes: twelveMiB, fillByte: 0x52)
        let w3 = makeValidWav(dataBytes: twelveMiB, fillByte: 0x53)
        XCTAssertThrowsError(try store.importPayloads(
            [LibraryImportPayload(name: "x.nano-preset.json", bytes: Data("{}".utf8))],
            irAssets: ["a": w1, "b": w2, "c": w3]
        )) { err in
            guard case LibraryStoreError.oversizeFile = err else {
                return XCTFail("Expected oversizeFile, got \(err)")
            }
        }
    }

    // MARK: - 5. Non-Destructive Export JSON & Sibling WAV Collision Safety

    func testExportPresetSiblingWavCollisionSafetyAndRollback() throws {
        let wav = makeValidWav(dataBytes: 128, fillByte: 0x77)
        let md5 = Transfer.md5Hex([UInt8](wav))
        let doc = makePresetJSON(
            name: "Cloud Cab Preset",
            cabName: "My Custom IR",
            cabSource: "cloud", cabMic: nil, cabPos: nil,
            wavRef: (file: "irs/my-custom-ir.wav", md5: md5)
        )
        let imported = try store.importPayloads([
            LibraryImportPayload(
                name: "cloud.nano-preset.json",
                bytes: Data((doc.pretty + "\n").utf8),
                irRefs: [LibraryImportIRRef(relPath: "irs/my-custom-ir.wav", inlineBytes: wav)]
            )
        ])
        let presetId = try XCTUnwrap(imported.results.first?.presetId)
        XCTAssertTrue(imported.results.first?.hasLocalIr == true)

        let exportDir = tempRoot.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)

        // 1. Default export (includeIrWav defaults to false) writes NO irs/ file
        let outDefault = exportDir.appendingPathComponent("default.nano-preset.json")
        let defaultRes = try store.exportPreset(id: presetId, to: outDefault)
        XCTAssertFalse(defaultRes.includedIrWav)
        XCTAssertFalse(FileManager.default.fileExists(atPath: exportDir.appendingPathComponent("irs").path))

        // 2. Collision safety: pre-existing DIFFERENT irs/my-custom-ir.wav must NOT be clobbered!
        let exportIrs = exportDir.appendingPathComponent("irs", isDirectory: true)
        try FileManager.default.createDirectory(at: exportIrs, withIntermediateDirectories: true)
        let preExistingOtherWav = makeValidWav(dataBytes: 128, fillByte: 0x99)
        let baseWavURL = exportIrs.appendingPathComponent("my-custom-ir.wav")
        try preExistingOtherWav.write(to: baseWavURL)

        let outColliding = exportDir.appendingPathComponent("with-ir.nano-preset.json")
        let collRes = try store.exportPreset(id: presetId, to: outColliding, includeIrWav: true)
        XCTAssertTrue(collRes.includedIrWav)
        let expectedSuffixFile = "irs/my-custom-ir-\(md5.prefix(8)).wav"
        XCTAssertEqual(collRes.irWavFile, expectedSuffixFile)
        // Original sibling WAV untouched!
        XCTAssertEqual(try Data(contentsOf: baseWavURL), preExistingOtherWav)
        // Collision-free suffix written with exact WAV bytes!
        XCTAssertEqual(try Data(contentsOf: exportDir.appendingPathComponent(expectedSuffixFile)), wav)

        // 3. Rollback on JSON write failure: newly created WAV is removed, pre-existing WAV is untouched!
        let failDir = tempRoot.appendingPathComponent("exports-fail", isDirectory: true)
        try FileManager.default.createDirectory(at: failDir, withIntermediateDirectories: true)
        store.onBeforePresetExportWrite = { throw LibraryStoreError.ioError("simulated disk full") }
        defer { store.onBeforePresetExportWrite = nil }

        XCTAssertThrowsError(try store.exportPreset(
            id: presetId,
            to: failDir.appendingPathComponent("boom.nano-preset.json"),
            includeIrWav: true
        ))
        // Newly written WAV must have been cleaned up on JSON export failure!
        XCTAssertFalse(FileManager.default.fileExists(atPath: failDir.appendingPathComponent("irs/my-custom-ir.wav").path))
    }

    // MARK: - Format versions: everything written says 1.0, stored files stay as they are, `format.newer` is passed on

    private static let versionExamples = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("format/examples", isDirectory: true)

    private func example(_ name: String, version: String) throws -> Data {
        guard case .object(var root) = try JSONValue.parse(Data(contentsOf: Self.versionExamples.appendingPathComponent(name))) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        root["formatVersion"] = .string(version)
        return Data(JSONValue.object(root).compact.utf8)
    }

    private func examplePreset(_ version: String) throws -> Data { try example("blues-club.nano-preset.json", version: version) }
    private func exampleBackup(_ version: String) throws -> Data { try example("whole-pedal.nano-backup.json", version: version) }

    private func version(at url: URL) throws -> String? { try JSONValue.parse(Data(contentsOf: url))["formatVersion"]?.stringValue }

    private func storedVersion(_ id: String) throws -> String? {
        let entry = try XCTUnwrap(store.loadIndex().entries[id])
        let onDisk = try version(at: tempRoot.appendingPathComponent(entry.file))
        XCTAssertEqual(entry.summary.formatVersion, onDisk, "index.json must say what the file says")
        XCTAssertEqual(try store.getPreset(id: id).entry.sha256, entry.sha256)
        return onDisk
    }

    private func backupURL(_ id: String) -> URL { tempRoot.appendingPathComponent("backups/\(id)/backup.nano-backup.json") }

    /// Puts a preset and a finished backup of `version` into the library as another editor would have left them.
    private func placeStoredFiles(version: String) throws -> (presetId: String, preset: URL, backupId: String, backup: URL) {
        try store.ensureLayout()
        let hex = version == "1.1" ? "0a1b2c4e" : "0a1b2c3d", backupId = version == "1.1" ? "2026-12-23-101010" : "2026-12-23-080646"
        let preset = tempRoot.appendingPathComponent("presets/stored-one-\(hex).nano-preset.json")
        try examplePreset(version).write(to: preset)
        let bytes = try exampleBackup(version), backup = backupURL(backupId)
        try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: backup)
        let manifest: JSONValue = [
            "schemaVersion": .number(1), "backupId": .string(backupId), "state": "complete", "inProgress": .bool(false),
            "interrupted": .bool(false), "incomplete": .bool(false),
            "startedAt": "2026-12-23T08:06:46Z", "finishedAt": "2026-12-23T08:10:00Z",
            "counts": ["ok": .number(0), "empty": .number(0), "partial": .number(0), "failed": .number(0)],
            "backupSha256": .string(LibraryStore.sha256Hex(bytes)),
        ]
        try Data(manifest.pretty.utf8).write(to: backup.deletingLastPathComponent().appendingPathComponent("manifest.json"))
        _ = try store.rebuildIndex()
        return ("p_\(hex)", preset, backupId, backup)
    }

    private func newer(_ warnings: [PresetFormatFinding]) -> Int { warnings.filter { $0.code == "format.newer" && $0.path == "formatVersion" }.count }

    /// Every way a file gets written, from a stored and a given file of `version`.
    private func checkEveryWriter(from version: String, warnings expected: Int) throws {
        let stored = try placeStoredFiles(version: version)
        let presetBytes = try Data(contentsOf: stored.preset), backupBytes = try Data(contentsOf: stored.backup)

        // Reading: the file still says its own version.
        let got = try store.getPreset(id: stored.presetId), gotBackup = try store.getBackup(backupId: stored.backupId)
        XCTAssertEqual(got.preset["formatVersion"], .string(version))
        XCTAssertEqual(gotBackup.backup["formatVersion"], .string(version))
        XCTAssertEqual([newer(got.warnings), newer(gotBackup.warnings)], [expected, expected])
        let inspection = try store.inspectBackup(backupId: stored.backupId)
        XCTAssertTrue(inspection.digestVerified)
        XCTAssertEqual(newer(inspection.warnings), expected)

        // Presets
        let saved = try store.savePreset(data: presetBytes), savedJSON = try store.savePreset(json: JSONValue.parse(presetBytes))
        let duplicate = try store.duplicatePreset(id: stored.presetId)
        let batch = try store.importPayloads([LibraryImportPayload(name: "given.nano-preset.json", bytes: presetBytes)])
        let one = try store.extractBackupPreset(backupId: stored.backupId, presetNumber: 1)
        let all = try store.extractBackupAll(backupId: stored.backupId)
        let taken = try store.importBackup(data: backupBytes, mode: .extractPresets)
        XCTAssertEqual([saved.warnings, savedJSON.warnings, duplicate.warnings, one.warnings, all.warnings, taken.warnings].map(newer),
                       Array(repeating: expected, count: 6), "save, save JSON, duplicate, extract one, extract all, import as presets")
        let item = try XCTUnwrap(batch.results.first)
        XCTAssertEqual(item.warnings.filter { $0.hasPrefix("formatVersion: The file has version \(version) of the format") }.count, expected, "\(item.warnings)")
        let ids = [saved.id, savedJSON.id, duplicate.id, one.id, try XCTUnwrap(item.presetId)] + all.extractedIds + taken.extractedIds
        XCTAssertGreaterThan(ids.count, 6)
        for id in ids { XCTAssertEqual(try storedVersion(id), "1.0", id) }

        // Backups: 1.0, and the checksum in the manifest fits what was written.
        let added = try store.importBackup(data: backupBytes, mode: .addBackup)
        let created = try store.createBackup()
        var manifest = created.manifest
        manifest.state = .complete
        manifest.inProgress = false
        manifest.incomplete = false
        let written = try store.saveBackup(backupId: created.backupId, backupData: backupBytes, manifest: manifest)
        XCTAssertEqual([newer(added.warnings), newer(written.warnings)], [expected, expected], "add backup, saveBackup")
        for id in [try XCTUnwrap(added.backupId), created.backupId] {
            XCTAssertEqual(try self.version(at: backupURL(id)), "1.0")
            XCTAssertTrue(try store.inspectBackup(backupId: id).digestVerified)
        }
        XCTAssertEqual(written.bytes, try Data(contentsOf: backupURL(created.backupId)).count)
        let offered = try store.importPayloads([LibraryImportPayload(name: "given.nano-backup.json", bytes: backupBytes)])
        XCTAssertEqual(offered.results.first?.warnings.filter { $0.hasPrefix("formatVersion: ") }.count, expected)

        // Exports, and only the version differs from the source.
        let outPreset = tempRoot.appendingPathComponent("out/a.nano-preset.json"), outBackup = tempRoot.appendingPathComponent("out/b.nano-backup.json")
        _ = try store.exportPreset(id: stored.presetId, to: outPreset)
        _ = try store.exportBackup(backupId: stored.backupId, to: outBackup)
        for (out, source) in [(outPreset, presetBytes), (outBackup, backupBytes), (backupURL(created.backupId), backupBytes)] {
            guard case .object(var expectedRoot) = try JSONValue.parse(source) else { return XCTFail("not an object") }
            expectedRoot["formatVersion"] = "1.0"
            XCTAssertEqual(try JSONValue.parse(Data(contentsOf: out)), .object(expectedRoot), out.lastPathComponent)
        }

        XCTAssertEqual(try Data(contentsOf: stored.preset), presetBytes, "a stored file is never rewritten for its version")
        XCTAssertEqual(try Data(contentsOf: stored.backup), backupBytes, "a stored backup is never rewritten for its version")
    }

    func testDraftSourcesAreReadQuietlyAndWrittenAsOnePointZero() throws { try checkEveryWriter(from: "1.0-draft.1", warnings: 0) }
    func testNewerSourcesKeepTheirWarningAndAreWrittenAsOnePointZero() throws { try checkEveryWriter(from: "1.1", warnings: 1) }
    func testCurrentSourcesAreQuiet() throws { try checkEveryWriter(from: "1.0", warnings: 0) }

    func testACurrentFileIsStoredByteForByte() throws {
        let bytes = try examplePreset("1.0")
        let saved = try store.savePreset(data: bytes)
        XCTAssertEqual(try Data(contentsOf: tempRoot.appendingPathComponent(saved.entry.file)), bytes)
    }

    func testOtherVersionsAreRefusedNotTurnedIntoOnePointZero() throws {
        for bad in ["1.0\n", "1.0\r\n", "1.01", "1.0.0", "1.0-draft.2", "2.0"] {
            let preset = try examplePreset(bad), backup = try exampleBackup(bad)
            XCTAssertThrowsError(try store.savePreset(data: preset), bad.debugDescription) { err in
                guard case LibraryStoreError.invalidPreset(let errors) = err else { return XCTFail("\(err)") }
                XCTAssertEqual(errors.map(\.code), ["format.version"])
            }
            let batch = try store.importPayloads([LibraryImportPayload(name: "bad.nano-preset.json", bytes: preset)])
            XCTAssertEqual(batch.results.map(\.code), ["format.version"])
            for mode in [LibraryBackupImportMode.addBackup, .extractPresets] {
                XCTAssertThrowsError(try store.importBackup(data: backup, mode: mode), bad.debugDescription) { err in
                    guard case LibraryStoreError.invalidBackup(let errors) = err else { return XCTFail("\(err)") }
                    XCTAssertEqual(errors.map(\.code), ["format.version"])
                }
            }
        }
        XCTAssertEqual(try store.loadIndex().entries.count, 0)
        XCTAssertEqual(try store.listBackups().count, 0)
    }

    // MARK: - 6. Backup Integrity Gate (malformed digest, manifestInvalid, in_progress null-digest — incl. Extract All!)

    func testBackupIntegrityFailsClosedAcrossExtractExportAndExtractAll() throws {
        let backupBytes = try makeBackupData(usedSlots: [(1, "Clean One"), (2, "Lead Two")])

        // A. Valid verified backup succeeds across inspect, extractPreset, extractAll, exportBackup
        let okCreated = try store.createBackup()
        var finManifest = okCreated.manifest
        finManifest.state = .complete
        finManifest.inProgress = false
        finManifest.incomplete = false
        _ = try store.saveBackup(backupId: okCreated.backupId, backupData: backupBytes, manifest: finManifest)

        let okInsp = try store.inspectBackup(backupId: okCreated.backupId)
        XCTAssertTrue(okInsp.manifestValid)
        XCTAssertTrue(okInsp.digestVerified)
        let extOne = try store.extractBackupPreset(backupId: okCreated.backupId, presetNumber: 1)
        XCTAssertEqual(extOne.entry.name, "Clean One")
        let extAll = try store.extractBackupAll(backupId: okCreated.backupId, folder: "From Backup")
        XCTAssertEqual(extAll.extractedCount, 2)
        let expOut = tempRoot.appendingPathComponent("exported.nano-backup.json")
        let expRes = try store.exportBackup(backupId: okCreated.backupId, to: expOut)
        XCTAssertGreaterThan(expRes.bytes, 0)

        // B. in_progress backup with NULL digest (backup.nano-backup.json written, manifest has backupSha256: null)
        let inProgCreated = try store.createBackup(startedAt: Date().addingTimeInterval(2))
        let inProgDir = tempRoot.appendingPathComponent(inProgCreated.relDir)
        try backupBytes.write(to: inProgDir.appendingPathComponent(LibraryStore.backupFileName))
        // manifest.json created by createBackup has state: "in_progress", inProgress: true, backupSha256: null!
        let inProgInsp = try store.inspectBackup(backupId: inProgCreated.backupId)
        XCTAssertTrue(inProgInsp.manifestValid)
        XCTAssertFalse(inProgInsp.digestVerified, "in_progress null-digest backup MUST NOT report digestVerified")
        XCTAssertThrowsError(try store.extractBackupPreset(backupId: inProgCreated.backupId, presetNumber: 1))
        XCTAssertThrowsError(try store.extractBackupAll(backupId: inProgCreated.backupId))
        XCTAssertThrowsError(try store.exportBackup(backupId: inProgCreated.backupId, to: tempRoot.appendingPathComponent("fail-inprog.json")))

        // C. Malformed backupSha256 in manifest.json -> manifestValid == false, digestVerified == false, ALL fail closed!
        let badShaCreated = try store.createBackup(startedAt: Date().addingTimeInterval(4))
        let badShaDir = tempRoot.appendingPathComponent(badShaCreated.relDir)
        try backupBytes.write(to: badShaDir.appendingPathComponent(LibraryStore.backupFileName))
        let badShaManifest = """
        {
          "schemaVersion": 1,
          "backupId": "\(badShaCreated.backupId)",
          "state": "complete",
          "inProgress": false,
          "backupSha256": "not-a-valid-64-hex-sha256"
        }
        """
        try Data(badShaManifest.utf8).write(to: badShaDir.appendingPathComponent(LibraryStore.manifestFileName))

        let badShaInsp = try store.inspectBackup(backupId: badShaCreated.backupId)
        XCTAssertFalse(badShaInsp.manifestValid)
        XCTAssertFalse(badShaInsp.digestVerified)
        XCTAssertThrowsError(try store.extractBackupPreset(backupId: badShaCreated.backupId, presetNumber: 1))
        XCTAssertThrowsError(try store.extractBackupAll(backupId: badShaCreated.backupId))
        XCTAssertThrowsError(try store.exportBackup(backupId: badShaCreated.backupId, to: tempRoot.appendingPathComponent("fail-badsha.json")))

        // D. Missing manifest.json -> manifestValid == false, ALL fail closed!
        let missingManCreated = try store.createBackup(startedAt: Date().addingTimeInterval(6))
        let missingManDir = tempRoot.appendingPathComponent(missingManCreated.relDir)
        try backupBytes.write(to: missingManDir.appendingPathComponent(LibraryStore.backupFileName))
        try FileManager.default.removeItem(at: missingManDir.appendingPathComponent(LibraryStore.manifestFileName))

        let missingInsp = try store.inspectBackup(backupId: missingManCreated.backupId)
        XCTAssertFalse(missingInsp.manifestValid)
        XCTAssertFalse(missingInsp.digestVerified)
        XCTAssertThrowsError(try store.extractBackupPreset(backupId: missingManCreated.backupId, presetNumber: 1))
        XCTAssertThrowsError(try store.extractBackupAll(backupId: missingManCreated.backupId))
        XCTAssertThrowsError(try store.exportBackup(backupId: missingManCreated.backupId, to: tempRoot.appendingPathComponent("fail-missing.json")))
    }

    // MARK: - 7. Capture-File Guard (Case-Insensitive & Symlink-Safe)

    func testCaptureFileRejectionCaseInsensitiveAndSymlinkSafe() throws {
        let dropDir = tempRoot.appendingPathComponent("drop-captures", isDirectory: true)
        try FileManager.default.createDirectory(at: dropDir, withIntermediateDirectories: true)

        let cnsFile = dropDir.appendingPathComponent("my-amp.CNS")
        let namFile = dropDir.appendingPathComponent("profile.nam")
        let binFile = dropDir.appendingPathComponent("weights.BIN")
        try Data([0xDE, 0xAD, 0xBE, 0xEF]).write(to: cnsFile)
        try Data([0x01, 0x02, 0x03, 0x04]).write(to: namFile)
        try Data([0x05, 0x06, 0x07, 0x08]).write(to: binFile)

        // Symlink with innocent `.json` name pointing to `.CNS` capture file!
        let sneakyLink = dropDir.appendingPathComponent("innocent.nano-preset.json")
        try FileManager.default.createSymbolicLink(at: sneakyLink, withDestinationURL: cnsFile)

        let batch = try store.importFromDiskURLs([cnsFile, namFile, binFile, sneakyLink])
        XCTAssertEqual(batch.importedCount, 0)
        XCTAssertEqual(batch.rejectedCount, 4)
        for item in batch.results {
            XCTAssertEqual(item.status, .rejected)
            XCTAssertEqual(item.code, "capture.forbidden", "Expected capture.forbidden for \(item.name)")
            XCTAssertEqual(item.error, LibraryCore.captureRejectMessage)
        }
    }

    // MARK: - Astra Round-1 Regression Tests (P1 1-3, P2 4-8)

    /// P1 (1): Backups inside the managed library backups/ folder must NEVER re-enter as unchecked external imports.
    func testManagedBackupCannotReenterAsExternalImport() throws {
        let backupBytes = try makeBackupData(usedSlots: [(1, "Managed One")])
        let inProg = try store.createBackup()
        let managedBackupURL = tempRoot
            .appendingPathComponent(inProg.relDir, isDirectory: true)
            .appendingPathComponent(LibraryStore.backupFileName)
        try backupBytes.write(to: managedBackupURL)

        let resFile = try store.importFromDiskURLs([managedBackupURL])
        XCTAssertEqual(resFile.backupCount, 0, "Managed backup file must NOT be accepted as external backup")
        XCTAssertEqual(resFile.importedCount, 0)
        XCTAssertEqual(resFile.rejectedCount, 1)
        XCTAssertEqual(resFile.results.first?.code, "backup.managed")

        let managedBackupsDir = tempRoot.appendingPathComponent(LibraryStore.backupsDirectoryName, isDirectory: true)
        let resDir = try store.importFromDiskURLs([managedBackupsDir])
        XCTAssertEqual(resDir.backupCount, 0, "Managed backups/ folder must NOT be re-imported as external data")
        XCTAssertGreaterThanOrEqual(resDir.rejectedCount, 1)
        XCTAssertTrue(resDir.results.allSatisfy { $0.status == .rejected })
    }

    /// P2 (4): Cumulative 32 MiB WAV cap must NOT be bypassed via a 33rd inline reference.
    func testInlineWavCapCannotBeBypassedPastRef32() throws {
        let twelveMiB = 12 * 1024 * 1024
        let w1 = makeValidWav(dataBytes: twelveMiB, fillByte: 0x11)
        let w2 = makeValidWav(dataBytes: twelveMiB, fillByte: 0x22)
        let w3 = makeValidWav(dataBytes: twelveMiB, fillByte: 0x33)
        let md5_3 = Transfer.md5Hex([UInt8](w3))
        let doc = makePresetJSON(
            name: "Bypass Ref 33",
            cabSource: "cloud", cabMic: nil, cabPos: nil,
            wavRef: (file: "irs/ref33.wav", md5: md5_3)
        )
        var refs: [LibraryImportIRRef] = (0..<32).map { i in
            LibraryImportIRRef(relPath: "irs/dummy-\(i).wav")
        }
        refs.append(LibraryImportIRRef(relPath: "irs/ref33.wav", inlineBytes: w3))

        XCTAssertThrowsError(try store.importPayloads(
            [LibraryImportPayload(name: "bypass.nano-preset.json", bytes: Data((doc.pretty + "\n").utf8), irRefs: refs)],
            irAssets: ["a": w1, "b": w2]
        )) { err in
            guard case LibraryStoreError.oversizeFile = err else {
                return XCTFail("Expected oversizeFile when ref #33 exceeds 32 MiB cumulative cap, got \(err)")
            }
        }
    }

    /// P2 (5): Export rollback must verify file identity (inode) and NEVER delete a replacement WAV written by another process.
    func testExportRollbackDoesNotDeleteReplacementWav() throws {
        let wav = makeValidWav(dataBytes: 128, fillByte: 0x61)
        let md5 = Transfer.md5Hex([UInt8](wav))
        let doc = makePresetJSON(
            name: "Replace Rollback",
            cabName: "Replace IR",
            cabSource: "cloud", cabMic: nil, cabPos: nil,
            wavRef: (file: "irs/replace-ir.wav", md5: md5)
        )
        let imp = try store.importPayloads([
            LibraryImportPayload(
                name: "rep.nano-preset.json",
                bytes: Data((doc.pretty + "\n").utf8),
                irRefs: [LibraryImportIRRef(relPath: "irs/replace-ir.wav", inlineBytes: wav)]
            )
        ])
        let presetId = try XCTUnwrap(imp.results.first?.presetId)
        let outDir = tempRoot.appendingPathComponent("export-replace", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let wavDst = outDir.appendingPathComponent("irs/replace-ir.wav")
        let replacementBytes = makeValidWav(dataBytes: 128, fillByte: 0xEE)

        store.onBeforePresetExportWrite = {
            // Simulate another process replacing the sibling WAV with a different file (new inode) before JSON write fails!
            let tmp = outDir.appendingPathComponent("irs/.replacement.tmp")
            try replacementBytes.write(to: tmp)
            _ = rename(tmp.path, wavDst.path)
            throw LibraryStoreError.ioError("simulated json export write error")
        }
        defer { store.onBeforePresetExportWrite = nil }

        XCTAssertThrowsError(try store.exportPreset(
            id: presetId,
            to: outDir.appendingPathComponent("out.nano-preset.json"),
            includeIrWav: true
        ))
        // Replacement WAV MUST still exist untouched!
        XCTAssertTrue(FileManager.default.fileExists(atPath: wavDst.path), "Rollback must NEVER delete a replacement WAV with a different inode")
        XCTAssertEqual(try? Data(contentsOf: wavDst), replacementBytes)
    }

    /// P2 (6): WAVCheck & LibraryStore.validateIrWav must validate blockAlign and full 16-byte WAVE_FORMAT_EXTENSIBLE GUID.
    func testWavCheckRejectsBadBlockAlignAndBogusExtensibleGuid() throws {
        // Bad blockAlign (channels=1, bits=16 => expected 2, write 4)
        var badAlign = makeValidWav(audioFormat: 1, channels: 1, sampleRate: 48000, bitsPerSample: 16, dataBytes: 64)
        badAlign[32] = 4 // blockAlign low byte (offset 12+8+12 = 32)
        badAlign[33] = 0
        XCTAssertThrowsError(try WAVCheck.check([UInt8](badAlign)))
        XCTAssertThrowsError(try LibraryStore.validateIrWav(badAlign))

        // WAVE_FORMAT_EXTENSIBLE (0xFFFE) with bogus subformat GUID (starts with 0x0001, rest zeroed)
        var bogusExt = Data()
        let dataLen = 64
        bogusExt.append(contentsOf: "RIFF".utf8)
        bogusExt.append(contentsOf: le32(UInt32(4 + 8 + 40 + 8 + dataLen)))
        bogusExt.append(contentsOf: "WAVE".utf8)
        bogusExt.append(contentsOf: "fmt ".utf8)
        bogusExt.append(contentsOf: le32(40))
        bogusExt.append(contentsOf: le16(0xFFFE))
        bogusExt.append(contentsOf: le16(1))
        bogusExt.append(contentsOf: le32(48000))
        bogusExt.append(contentsOf: le32(48000 * 4))
        bogusExt.append(contentsOf: le16(4))
        bogusExt.append(contentsOf: le16(32))
        bogusExt.append(contentsOf: le16(22))
        bogusExt.append(contentsOf: le16(32))
        bogusExt.append(contentsOf: le32(0))
        bogusExt.append(contentsOf: le16(3)) // IEEE float code but bogus zero tail!
        bogusExt.append(Data(repeating: 0, count: 14))
        bogusExt.append(contentsOf: "data".utf8)
        bogusExt.append(contentsOf: le32(UInt32(dataLen)))
        bogusExt.append(Data(repeating: 0, count: dataLen))
        XCTAssertThrowsError(try WAVCheck.check([UInt8](bogusExt)))
        XCTAssertThrowsError(try LibraryStore.validateIrWav(bogusExt))

        // Valid WAVE_FORMAT_EXTENSIBLE with true KSDATAFORMAT_SUBTYPE_IEEE_FLOAT GUID passes!
        var goodExt = bogusExt
        let validTail: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71]
        for (i, b) in validTail.enumerated() {
            goodExt[46 + i] = b // fmt body starts at 20, GUID tail starts at body+26 = 46
        }
        XCTAssertEqual(try WAVCheck.check([UInt8](goodExt)).format, 3)
        XCTAssertEqual(try LibraryStore.validateIrWav(goodExt).format, 3)
    }

    /// P2 (7): listBackups().digestVerified must verify actual backup bytes against manifest SHA-256, not just hex syntax.
    func testListBackupsDigestVerifiedChecksActualBytes() throws {
        let backupBytes = try makeBackupData(usedSlots: [(1, "Clean One")])
        let created = try store.createBackup()
        var fin = created.manifest
        fin.state = .complete
        fin.inProgress = false
        fin.incomplete = false
        _ = try store.saveBackup(backupId: created.backupId, backupData: backupBytes, manifest: fin)

        let beforeTamper = try store.listBackups()
        XCTAssertEqual(beforeTamper.first?.digestVerified, true)

        // Tamper with backup.nano-backup.json while keeping manifest.backupSha256 syntactically valid 64-hex!
        let backupURL = tempRoot.appendingPathComponent(created.relDir).appendingPathComponent(LibraryStore.backupFileName)
        var tampered = backupBytes
        tampered.append(0x20) // trailing space changes SHA-256 while remaining valid JSON
        try tampered.write(to: backupURL)

        let afterTamper = try store.listBackups()
        let item = try XCTUnwrap(afterTamper.first { $0.backupId == created.backupId })
        XCTAssertFalse(item.digestVerified, "listBackups MUST NOT report digestVerified=true when backup bytes fail SHA-256 check")
    }

    /// P2 (8): Passing >200 files must surface an explicit batch.limitExceeded rejection instead of silently truncating.
    func testImportFromDiskURLsReportsOverflowBeyond200Files() throws {
        let dir = tempRoot.appendingPathComponent("many-files", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var urls: [URL] = []
        for i in 0..<205 {
            let u = dir.appendingPathComponent(String(format: "f-%03d.txt", i))
            try Data("x".utf8).write(to: u)
            urls.append(u)
        }
        let batch = try store.importFromDiskURLs(urls)
        XCTAssertEqual(batch.truncatedCount, 5)
        XCTAssertTrue(batch.results.contains(where: { $0.code == "batch.limitExceeded" && $0.status == .rejected }),
                      "Overflow beyond 200 files must be explicitly reported instead of silently dropped")
    }

    /// P1 (2): Updating metadata with requireExistingFolder=true inside .index.lock must refuse a deleted folder instead of recreating it.
    func testRequireExistingFolderRefusesDeletedFolder() throws {
        let saved = try store.savePreset(json: makePresetJSON(name: "Folder Guard"))
        _ = try store.createFolder("Ephemeral")
        _ = try store.deleteFolder("Ephemeral")

        XCTAssertThrowsError(try store.updateMetadata(
            id: saved.id,
            folder: .some("Ephemeral"),
            requireExistingFolder: true
        )) { err in
            guard case LibraryStoreError.invalidMetadata = err else {
                return XCTFail("Expected invalidMetadata for deleted folder, got \(err)")
            }
        }
        let after = try store.browsePresets()
        XCTAssertFalse(after.folders.contains("Ephemeral"), "Deleted folder must NEVER be resurrected")
        XCTAssertNil(after.presets.first(where: { $0.id == saved.id })?.folder)
    }

    /// P1 (3): If committing index.json fails during trashPreset, the preset file MUST be rolled back from .trash/ to presets/.
    func testTrashPresetRollsBackFileOnIndexCommitFailure() throws {
        let saved = try store.savePreset(json: makePresetJSON(name: "Rollback Trash"))
        let presetURL = tempRoot.appendingPathComponent(saved.entry.file)
        let originalBytes = try Data(contentsOf: presetURL)

        store.onBeforeTrashIndexWrite = { throw LibraryStoreError.ioError("simulated index commit error") }
        defer { store.onBeforeTrashIndexWrite = nil }

        XCTAssertThrowsError(try store.trashPreset(id: saved.id))
        // Preset file MUST be restored back to presets/ and still readable via getPreset!
        XCTAssertTrue(FileManager.default.fileExists(atPath: presetURL.path), "Preset file must be rolled back to presets/ on index failure")
        XCTAssertEqual(try Data(contentsOf: presetURL), originalBytes)
        let rec = try store.getPreset(id: saved.id)
        XCTAssertEqual(rec.entry.name, "Rollback Trash")
        // .trash/ must not hold an orphaned copy
        let trashItems = try FileManager.default.contentsOfDirectory(atPath: tempRoot.appendingPathComponent(".trash").path)
        XCTAssertTrue(trashItems.isEmpty, "Failed trashPreset must leave .trash/ clean")
    }

    // MARK: - Astra Round-2 Regression Tests (3 P1 + 1 P2)

    /// Round-2 P1 (1): Hard-linked alias to a managed backup file outside `backups/` must NOT re-enter as external data.
    func testHardLinkedManagedBackupOutsideBackupsDirIsRejected() throws {
        let backupBytes = try makeBackupData(usedSlots: [(1, "HardLink Backup")])
        let inProg = try store.createBackup()
        let managedBackupURL = tempRoot
            .appendingPathComponent(inProg.relDir, isDirectory: true)
            .appendingPathComponent(LibraryStore.backupFileName)
        try backupBytes.write(to: managedBackupURL)

        // Create a hard link OUTSIDE `backups/` (different path, regular file, same dev+ino!)
        let externalDir = tempRoot.appendingPathComponent("external-alias", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        let hardLinkURL = externalDir.appendingPathComponent("sneaky-copy.nano-backup.json")
        XCTAssertEqual(link(managedBackupURL.path, hardLinkURL.path), 0, "Expected POSIX link() to succeed")

        let res = try store.importFromDiskURLs([hardLinkURL])
        XCTAssertEqual(res.backupCount, 0, "Hard-linked alias to managed backup must NEVER pass as external backup")
        XCTAssertEqual(res.importedCount, 0)
        XCTAssertEqual(res.rejectedCount, 1)
        XCTAssertEqual(res.results.first?.code, "backup.managed")
    }

    /// Round-2 P1 (2): Trash rollback must NEVER overwrite a concurrent replacement at presets/<file>, and must report rollback failure.
    func testTrashRollbackNeverOverwritesConcurrentReplacementAndReportsError() throws {
        let saved = try store.savePreset(json: makePresetJSON(name: "Original Preset"))
        let presetURL = tempRoot.appendingPathComponent(saved.entry.file)
        let replacementBytes = Data((makePresetJSON(name: "Concurrent Replacement").pretty + "\n").utf8)

        store.onBeforeTrashIndexWrite = {
            // Simulate a concurrent replacement appearing at the original preset path before index commit fails!
            try replacementBytes.write(to: presetURL, options: .atomic)
            throw LibraryStoreError.ioError("simulated index commit error")
        }
        defer { store.onBeforeTrashIndexWrite = nil }

        var caughtError: Error? = nil
        do {
            _ = try store.trashPreset(id: saved.id)
            XCTFail("Expected trashPreset to throw")
        } catch {
            caughtError = error
        }
        // Concurrent replacement at presets/<file> MUST survive untouched (never clobbered by renameat rollback)!
        XCTAssertEqual(try Data(contentsOf: presetURL), replacementBytes, "Trash rollback must NEVER overwrite a concurrent replacement file")
        // Original trashed file must still be preserved in .trash/ and the error must explicitly report rollback failure!
        let trashItems = try FileManager.default.contentsOfDirectory(atPath: tempRoot.appendingPathComponent(".trash").path)
        XCTAssertEqual(trashItems.count, 1, "Original trashed file must remain preserved in .trash/ when rollback cannot restore without clobbering")
        let desc = caughtError?.localizedDescription.lowercased() ?? ""
        XCTAssertTrue(desc.contains("rollback") || desc.contains(".trash"), "Error must report rollback failure: \(desc)")
    }

    /// Round-2/3 P2: Non-clobbering WAV publish must NEVER overwrite or unlink a concurrent public WAV
    /// that appears between JSON commit and WAV linkat, while still cleaning up its own private temp file.
    func testExportWavPublishNeverOverwritesOrUnlinksConcurrentPublicWav() throws {
        let wav = makeValidWav(dataBytes: 128, fillByte: 0x62)
        let md5 = Transfer.md5Hex([UInt8](wav))
        let doc = makePresetJSON(
            name: "Concurrent Publish",
            cabName: "Concurrent IR",
            cabSource: "cloud", cabMic: nil, cabPos: nil,
            wavRef: (file: "irs/concurrent-ir.wav", md5: md5)
        )
        let imp = try store.importPayloads([
            LibraryImportPayload(
                name: "concurrent.nano-preset.json",
                bytes: Data((doc.pretty + "\n").utf8),
                irRefs: [LibraryImportIRRef(relPath: "irs/concurrent-ir.wav", inlineBytes: wav)]
            )
        ])
        let presetId = try XCTUnwrap(imp.results.first?.presetId)
        let outDir = tempRoot.appendingPathComponent("export-concurrent-publish", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let irsDir = outDir.appendingPathComponent("irs", isDirectory: true)
        let wavDst = irsDir.appendingPathComponent("concurrent-ir.wav")
        let concurrentBytes = makeValidWav(dataBytes: 128, fillByte: 0xDD)

        store.onBeforeExportWavPublish = {
            // Concurrent process creates a file at the public WAV path right before non-clobbering linkat!
            try concurrentBytes.write(to: wavDst)
        }
        defer { store.onBeforeExportWavPublish = nil }

        XCTAssertThrowsError(try store.exportPreset(
            id: presetId,
            to: outDir.appendingPathComponent("out.nano-preset.json"),
            includeIrWav: true
        )) { err in
            guard case LibraryStoreError.alreadyExists = err else {
                return XCTFail("Expected alreadyExists on concurrent WAV collision, got \(err)")
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: wavDst.path), "Non-clobbering publish must NEVER delete or overwrite concurrent WAV")
        XCTAssertEqual(try? Data(contentsOf: wavDst), concurrentBytes)
        // Verify our private staged temp file was cleaned up!
        let irsEntries = try FileManager.default.contentsOfDirectory(atPath: irsDir.path)
        XCTAssertEqual(irsEntries, ["concurrent-ir.wav"], "Private staged WAV temp file must be cleaned up")
    }

    /// Round-2 P1 (3): Disk import with requireExistingFolder=true must fall back to folder=nil (All Presets)
    /// when the selected folder was deleted while import was in flight, rather than resurrecting the deleted folder.
    func testImportWithDeletedSelectedFolderFallsBackToAllInsteadOfResurrectingFolder() throws {
        _ = try store.createFolder("DoomedFolder")
        _ = try store.deleteFolder("DoomedFolder")

        let dropDir = tempRoot.appendingPathComponent("drop-folder-race", isDirectory: true)
        try FileManager.default.createDirectory(at: dropDir, withIntermediateDirectories: true)
        let presetFile = dropDir.appendingPathComponent("imported.nano-preset.json")
        try Data((makePresetJSON(name: "Orphan Safe").pretty + "\n").utf8).write(to: presetFile)

        let res = try store.importFromDiskURLs([presetFile], folder: "DoomedFolder", requireExistingFolder: true)
        XCTAssertEqual(res.importedCount, 1)
        let browse = try store.browsePresets()
        XCTAssertFalse(browse.folders.contains("DoomedFolder"), "Deleted selected folder must NOT be recreated by a pending disk import")
        let entry = try XCTUnwrap(browse.presets.first { $0.name == "Orphan Safe" })
        XCTAssertNil(entry.folder, "Preset must import safely into All Presets (folder: nil)")
    }

    // MARK: - Astra Round-3 Regression Tests (1 P1 + 1 P2)

    /// Round-3 P1: If a managed backup subdirectory cannot be listed (e.g. chmod 000), inventory is incomplete
    /// and importFromDiskURLs MUST fail closed for multiply-linked external candidates (st_nlink > 1).
    func testUnreadableManagedBackupSubdirFailsClosedForExternalHardLink() throws {
        let backupBytes = try makeBackupData(usedSlots: [(1, "Unreadable Subdir Backup")])
        let inProg = try store.createBackup()
        let backupSubdir = tempRoot.appendingPathComponent(inProg.relDir, isDirectory: true)
        let managedBackupURL = backupSubdir.appendingPathComponent(LibraryStore.backupFileName)
        try backupBytes.write(to: managedBackupURL)

        let externalDir = tempRoot.appendingPathComponent("external-unreadable-alias", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        let hardLinkURL = externalDir.appendingPathComponent("sneaky-unreadable.nano-backup.json")
        XCTAssertEqual(link(managedBackupURL.path, hardLinkURL.path), 0, "Expected POSIX link() to succeed")

        // Make the managed backup subdirectory unreadable so enumeration cannot list its contents!
        XCTAssertEqual(chmod(backupSubdir.path, 0), 0, "Expected chmod 000 to succeed")
        defer { _ = chmod(backupSubdir.path, 0o700) }

        let res = try store.importFromDiskURLs([hardLinkURL])
        XCTAssertEqual(res.backupCount, 0, "External hard link to unreadable managed backup subdir must fail closed")
        XCTAssertEqual(res.importedCount, 0)
        XCTAssertEqual(res.rejectedCount, 1)
        XCTAssertEqual(res.results.first?.code, "backup.managed")
    }

    /// Round-3 P2: Export must stage WAV in a private temp file and NEVER publish or unlink a public WAV path
    /// before JSON commits, eliminating the fstatat->unlinkat TOCTOU race completely.
    func testExportPresetStagesPrivateTempAndNeverUnlinksPublicWav() throws {
        let wav = makeValidWav(dataBytes: 128, fillByte: 0x64)
        let md5 = Transfer.md5Hex([UInt8](wav))
        let doc = makePresetJSON(
            name: "Staged Export",
            cabName: "Staged IR",
            cabSource: "cloud", cabMic: nil, cabPos: nil,
            wavRef: (file: "irs/staged-ir.wav", md5: md5)
        )
        let imp = try store.importPayloads([
            LibraryImportPayload(
                name: "staged.nano-preset.json",
                bytes: Data((doc.pretty + "\n").utf8),
                irRefs: [LibraryImportIRRef(relPath: "irs/staged-ir.wav", inlineBytes: wav)]
            )
        ])
        let presetId = try XCTUnwrap(imp.results.first?.presetId)
        let outDir = tempRoot.appendingPathComponent("export-staged", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let irsDir = outDir.appendingPathComponent("irs", isDirectory: true)
        let wavDst = irsDir.appendingPathComponent("staged-ir.wav")
        let concurrentBytes = makeValidWav(dataBytes: 128, fillByte: 0xAB)

        store.onBeforePresetExportWrite = {
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: wavDst.path),
                "Public WAV path must NOT be published before JSON commit"
            )
            // Concurrent process writes its own file at the public WAV path right as JSON export fails!
            try concurrentBytes.write(to: wavDst)
            throw LibraryStoreError.ioError("simulated json write failure")
        }
        defer { store.onBeforePresetExportWrite = nil }

        XCTAssertThrowsError(try store.exportPreset(
            id: presetId,
            to: outDir.appendingPathComponent("out.nano-preset.json"),
            includeIrWav: true
        ))
        XCTAssertEqual(try? Data(contentsOf: wavDst), concurrentBytes, "Concurrent public WAV must NEVER be unlinked on failure")
        // Verify no stray hidden temp files remain in irs/ or export dir!
        let irsEntries = try FileManager.default.contentsOfDirectory(atPath: irsDir.path)
        XCTAssertEqual(irsEntries, ["staged-ir.wav"], "Private staged WAV temp file must be cleaned up without touching public WAV")
        let rootEntries = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
        XCTAssertEqual(rootEntries, ["irs"], "Private staged JSON temp file must be cleaned up")
    }
}
