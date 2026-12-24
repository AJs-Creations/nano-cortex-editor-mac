// Pure offline local library logic (item 332, Phase C).
// Headless and UI-free inside NanoCore, mirroring Electron's pro/library-core.js
// for exact filtering, sorting, offline signal-chain preview, block inspection,
// filename classification, UUID validation, and loudness notice parity.

import Foundation

// MARK: - Navigation & Filter Types

public enum LibraryQuickView: String, CaseIterable, Equatable, Sendable {
    case all
    case favorites
    case backups
    case recent

    public var title: String {
        switch self {
        case .all: "All Presets"
        case .favorites: "Favorites"
        case .backups: "Pedal Backups"
        case .recent: "Recently Added"
        }
    }
}

public enum LibraryBrowseSort: String, CaseIterable, Equatable, Sendable {
    case updated
    case name
    case added
    case tempo

    public var title: String {
        switch self {
        case .updated: "Updated"
        case .name: "Name"
        case .added: "Added"
        case .tempo: "Tempo"
        }
    }
}

public enum LibraryLayoutMode: String, CaseIterable, Equatable, Sendable {
    case list
    case grid
}

public enum LibraryStageKey: String, CaseIterable, Equatable, Sendable, Identifiable {
    case gate, pre1, pre2, capture, cab, post1, post2, post3

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .gate: "Gate"
        case .pre1: "Pre 1"
        case .pre2: "Pre 2"
        case .capture: "Capture"
        case .cab: "Cab / IR"
        case .post1: "Post 1"
        case .post2: "Post 2"
        case .post3: "Post 3"
        }
    }

    public var fxSlot: Slot? { Slot(rawValue: rawValue) }
}

public struct LibraryBrowseItem: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let tags: [String]
    public let folder: String?
    public let favorite: Bool
    public let notes: String
    public let irMd5: String?
    public let hasLocalIr: Bool
    public let addedAt: String
    public let updatedAt: String
    public let summary: LibraryEntrySummary

    public init(
        id: String,
        entry: LibraryIndexEntry,
        hasLocalIr: Bool
    ) {
        self.id = id
        self.name = entry.name
        self.tags = entry.tags
        self.folder = entry.folder
        self.favorite = entry.favorite
        self.notes = entry.notes ?? ""
        self.irMd5 = entry.irMd5
        self.hasLocalIr = hasLocalIr
        self.addedAt = entry.addedAt
        self.updatedAt = entry.updatedAt
        self.summary = entry.summary
    }
}

public struct LibraryBrowseResult: Equatable, Sendable {
    public let folders: [String]
    public let presets: [LibraryBrowseItem]

    public init(folders: [String], presets: [LibraryBrowseItem]) {
        self.folders = folders
        self.presets = presets
    }
}

public struct LibraryTagCount: Equatable, Sendable, Identifiable {
    public let tag: String
    public let key: String
    public let count: Int

    public var id: String { key }
}

public struct LibraryFilterOptions: Equatable, Sendable {
    public var view: LibraryQuickView
    public var folder: String?
    public var tags: [String]
    public var query: String
    public var captureSource: String
    public var cabSource: String
    public var effectModel: String
    public var sort: LibraryBrowseSort
    public var now: Date

    public init(
        view: LibraryQuickView = .all,
        folder: String? = nil,
        tags: [String] = [],
        query: String = "",
        captureSource: String = "",
        cabSource: String = "",
        effectModel: String = "",
        sort: LibraryBrowseSort = .updated,
        now: Date = Date()
    ) {
        self.view = view
        self.folder = folder
        self.tags = tags
        self.query = query
        self.captureSource = captureSource
        self.cabSource = cabSource
        self.effectModel = effectModel
        self.sort = sort
        self.now = now
    }
}

public struct LibraryFileClassification: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case preset
        case backup
        case json
        case capture
        case wav
        case unsupported
        case invalid
    }

    public let kind: Kind
    public let allowed: Bool
    public let code: String
    public let message: String
}

// MARK: - Offline Chain & Inspector Models

public struct LibraryOfflineChainBlock: Equatable, Sendable, Identifiable {
    public let key: LibraryStageKey
    public let label: String
    public let category: String
    public let on: Bool
    public let empty: Bool
    public let unknown: Bool
    public let unread: Bool
    public let title: String
    public let sub: String

    public var id: String { key.rawValue }
}

public struct LibraryOfflineBlockRow: Equatable, Sendable, Identifiable {
    public let id: String
    public let label: String
    public let value: String
    public let raw: String?
    public let mono: Bool

    public init(label: String, value: String, raw: String? = nil, mono: Bool = false) {
        self.id = "\(label)|\(value)|\(raw ?? "")"
        self.label = label
        self.value = value
        self.raw = raw
        self.mono = mono
    }
}

public struct LibraryOfflineBlockDetail: Equatable, Sendable {
    public let key: LibraryStageKey
    public let label: String
    public let title: String
    public let category: String
    public let on: Bool
    public let empty: Bool
    public let unread: Bool
    public let unknown: Bool
    public let cloudUUID: String?
    public let rows: [LibraryOfflineBlockRow]
    public let notes: [String]
}

public struct LibraryExpressionCount: Equatable, Sendable {
    public let sweeps: Int
    public let switches: Int
    public var total: Int { sweeps + switches }
}

public struct LibraryLoudnessSafety: Equatable, Sendable {
    public var ampLevelStep: Double
    public var captureVolumeDbStep: Double
    public var captureVolumeDbMax: Double
    public var cabLevelDbStep: Double
    public var cabLevelDbMax: Double

    public static let standard = LibraryLoudnessSafety(
        ampLevelStep: 2.0,
        captureVolumeDbStep: 6.0,
        captureVolumeDbMax: 6.0,
        cabLevelDbStep: 6.0,
        cabLevelDbMax: 3.0
    )

    public init(
        ampLevelStep: Double,
        captureVolumeDbStep: Double,
        captureVolumeDbMax: Double,
        cabLevelDbStep: Double,
        cabLevelDbMax: Double
    ) {
        self.ampLevelStep = ampLevelStep
        self.captureVolumeDbStep = captureVolumeDbStep
        self.captureVolumeDbMax = captureVolumeDbMax
        self.cabLevelDbStep = cabLevelDbStep
        self.cabLevelDbMax = cabLevelDbMax
    }
}

// MARK: - LibraryCore

public enum LibraryCore {
    public static let captureRejectMessage =
        "Capture files can’t be stored in the preset library. Presets reference captures on Cortex Cloud or your pedal."

    private static let uuidRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\z", options: .caseInsensitive)
    }()

    /// Maps lowercase model name -> Models.swift category (matches `Theme.category` keys in App).
    private static let modelCategoryByName: [String: String] = {
        var map: [String: String] = [:]
        for slot in Slot.allCases {
            for m in Models.list(for: slot.rawValue) where m.id != nil {
                map[m.name.lowercased()] = m.category
            }
        }
        return map
    }()

    /// Maps varint integer effect ID -> Models.swift category.
    private static let modelCategoryById: [Int: String] = {
        var map: [Int: String] = [:]
        for slot in Slot.allCases {
            for m in Models.list(for: slot.rawValue) {
                guard let idBytes = m.id, let v = decodeVarint(idBytes) else { continue }
                map[v] = m.category
            }
        }
        return map
    }()

    private static func decodeVarint(_ bytes: [UInt8]) -> Int? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        for b in bytes {
            value |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 {
                return Int(exactly: value)
            }
            shift += 7
            if shift >= 64 { return nil }
        }
        return nil
    }

    public static func isValidCloudUUID(_ value: String?) -> Bool {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        return uuidRegex.firstMatch(in: raw, range: range) != nil
    }

    public static func normalizedCloudUUID(_ value: String?) -> String? {
        guard isValidCloudUUID(value), let raw = value else { return nil }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func categoryForEffect(name: String?, id: Int? = nil) -> String {
        if let name, !name.isEmpty {
            let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let cat = modelCategoryByName[lower] { return cat }
            // Check aliases via bundled effects.json
            if let eff = NanoPresetChecker.shared.effects.byName[name]
                ?? NanoPresetChecker.shared.effects.effects.first(where: { $0.name.lowercased() == lower || $0.aliases.contains(where: { $0.lowercased() == lower }) }),
               let cat = modelCategoryByName[eff.name.lowercased()] ?? modelCategoryById[eff.id] {
                return cat
            }
        }
        if let id, let cat = modelCategoryById[id] { return cat }
        return "Utility"
    }

    public static func classifyFilename(_ filename: String) -> LibraryFileClassification {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init) ?? ""
        if base.isEmpty {
            return .init(kind: .invalid, allowed: false, code: "file.empty", message: "Unnamed file cannot be imported.")
        }
        if LibraryStore.isForbiddenCaptureExtension(base) {
            return .init(kind: .capture, allowed: false, code: "capture.forbidden", message: captureRejectMessage)
        }
        let lower = base.lowercased()
        if lower.hasSuffix(".nano-backup.json") {
            return .init(kind: .backup, allowed: true, code: "ok", message: "")
        }
        if lower.hasSuffix(".nano-preset.json") {
            return .init(kind: .preset, allowed: true, code: "ok", message: "")
        }
        if lower.hasSuffix(".json") {
            return .init(kind: .json, allowed: true, code: "ok", message: "")
        }
        if lower.hasSuffix(".wav") {
            return .init(
                kind: .wav,
                allowed: false,
                code: "wav.standalone",
                message: "Standalone .wav files can’t be imported as presets. Drop a preset folder containing both the .nano-preset.json and irs/*.wav."
            )
        }
        return .init(
            kind: .unsupported,
            allowed: false,
            code: "file.unsupported",
            message: "Unsupported file type. Drop .nano-preset.json or .nano-backup.json files."
        )
    }

    public static func extractTagCounts(_ presets: [LibraryBrowseItem]) -> [LibraryTagCount] {
        var counts: [String: (tag: String, count: Int)] = [:]
        for preset in presets {
            var seenInPreset = Set<String>()
            for raw in preset.tags {
                let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { continue }
                let key = clean.lowercased()
                if seenInPreset.contains(key) { continue }
                seenInPreset.insert(key)
                if let cur = counts[key] {
                    counts[key] = (cur.tag, cur.count + 1)
                } else {
                    counts[key] = (clean, 1)
                }
            }
        }
        return counts.map { LibraryTagCount(tag: $0.value.tag, key: $0.key, count: $0.value.count) }
            .sorted { a, b in
                if a.count != b.count { return a.count > b.count }
                return a.tag.localizedCaseInsensitiveCompare(b.tag) == .orderedAscending
            }
    }

    public static func extractEffectModels(_ presets: [LibraryBrowseItem]) -> [String] {
        var map: [String: String] = [:]
        for preset in presets {
            for name in preset.summary.effects {
                let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { continue }
                let key = clean.lowercased()
                if map[key] == nil { map[key] = clean }
            }
        }
        return map.values.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    public static func filterAndSort(_ presets: [LibraryBrowseItem], options: LibraryFilterOptions = .init()) -> [LibraryBrowseItem] {
        let folderKey = options.folder?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let activeTags = options.tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        let query = options.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let capSource = options.captureSource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cabSource = options.cabSource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fxModel = options.effectModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let recentWindowSeconds: TimeInterval = 14 * 24 * 60 * 60
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let filtered = presets.filter { item in
            if options.view == .favorites && !item.favorite { return false }
            if !folderKey.isEmpty {
                guard item.folder?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == folderKey else {
                    return false
                }
            }
            // Multi-tag AND filter
            if !activeTags.isEmpty {
                let itemTags = Set(item.tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
                for req in activeTags {
                    if !itemTags.contains(req) { return false }
                }
            }
            if !capSource.isEmpty {
                let actual = (item.summary.captureSource ?? "unknown").lowercased()
                if actual != capSource { return false }
            }
            if !cabSource.isEmpty {
                let actual = (item.summary.cabSource ?? "unknown").lowercased()
                if actual != cabSource { return false }
            }
            if !fxModel.isEmpty {
                let hit = item.summary.effects.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == fxModel }
                if !hit { return false }
            }
            if !query.isEmpty {
                var parts: [String] = [item.name]
                if !item.notes.isEmpty { parts.append(item.notes) }
                if let f = item.folder, !f.isEmpty { parts.append(f) }
                parts.append(contentsOf: item.tags)
                if let c = item.summary.captureName { parts.append(c) }
                if let c = item.summary.cabName { parts.append(c) }
                if let m = item.summary.cabMic { parts.append(m) }
                parts.append(contentsOf: item.summary.effects)
                let hay = parts.joined(separator: " ").lowercased()
                if !hay.contains(query) { return false }
            }
            if options.view == .recent {
                let tsStr = !item.addedAt.isEmpty ? item.addedAt : item.updatedAt
                if let date = iso.date(from: tsStr) ?? isoFrac.date(from: tsStr) {
                    if options.now.timeIntervalSince(date) > recentWindowSeconds { return false }
                }
            }
            return true
        }

        return filtered.sorted { a, b in
            switch options.sort {
            case .name:
                let cmp = a.name.localizedCaseInsensitiveCompare(b.name)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return a.id < b.id
            case .added:
                if a.addedAt != b.addedAt { return a.addedAt > b.addedAt }
                return a.id < b.id
            case .tempo:
                let ta = a.summary.tempoBpm ?? Double.infinity
                let tb = b.summary.tempoBpm ?? Double.infinity
                if ta != tb { return ta < tb }
                let cmp = a.name.localizedCaseInsensitiveCompare(b.name)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return a.id < b.id
            case .updated:
                let ua = !a.updatedAt.isEmpty ? a.updatedAt : a.addedAt
                let ub = !b.updatedAt.isEmpty ? b.updatedAt : b.addedAt
                if ua != ub { return ua > ub }
                return a.id < b.id
            }
        }
    }

    public static func countExpression(presetDoc: JSONValue) -> LibraryExpressionCount {
        let p = presetDoc["preset"] ?? presetDoc
        let sweeps = p["expression"]?["sweeps"]?.objectValue?.count ?? 0
        let switches = p["expression"]?["switches"]?.objectValue?.count ?? 0
        return LibraryExpressionCount(sweeps: sweeps, switches: switches)
    }

    public static func formatParamValue(_ entry: JSONValue?) -> String {
        guard case .object(let obj)? = entry else { return "—" }
        guard let val = obj["value"], val != .null else {
            if let raw = obj["raw"] { return "Raw \(formatScalar(raw))" }
            return "—"
        }
        let base = formatScalar(val)
        if let unit = obj["unit"]?.stringValue, !unit.isEmpty {
            return unit == "%" ? "\(base)%" : "\(base) \(unit)"
        }
        return base
    }

    private static func formatScalar(_ value: JSONValue) -> String {
        switch value {
        case .string(let s): return s
        case .bool(let b): return b ? "On" : "Off"
        case .number(let n):
            if n.isFinite && n.rounded() == n && abs(n) < 1e12 {
                return String(Int64(n))
            }
            return String(n)
        case .null: return "—"
        default: return value.compact
        }
    }

    private static func rawString(_ entry: JSONValue?) -> String? {
        guard case .object(let obj)? = entry, let raw = obj["raw"], raw != .null else { return nil }
        return formatScalar(raw)
    }

    public static func buildOfflineChain(
        presetDoc: JSONValue,
        effectsTable: PresetEffectTable = NanoPresetChecker.shared.effects
    ) -> [LibraryOfflineChainBlock] {
        let p = presetDoc["preset"] ?? presetDoc
        var blocks: [LibraryOfflineChainBlock] = []

        // Gate
        let gate = p["gate"]
        blocks.append(LibraryOfflineChainBlock(
            key: .gate,
            label: LibraryStageKey.gate.label,
            category: "Gate",
            on: gate?["on"]?.boolValue == true,
            empty: false,
            unknown: false,
            unread: false,
            title: "Noise Gate",
            sub: formatParamValue(gate?["reduction"])
        ))

        func addFX(_ stage: LibraryStageKey) {
            guard let fx = p["effects"]?[stage.rawValue], fx != .null else {
                blocks.append(LibraryOfflineChainBlock(
                    key: stage,
                    label: stage.label,
                    category: "None",
                    on: false,
                    empty: true,
                    unknown: false,
                    unread: false,
                    title: "Empty",
                    sub: ""
                ))
                return
            }
            let modelName = fx["model"]?.stringValue
            let modelId = fx["id"]?.intValue
            let def: PresetEffectTable.Effect? = {
                if let m = modelName, let found = effectsTable.byName[m] ?? effectsTable.effects.first(where: { $0.name.caseInsensitiveCompare(m) == .orderedSame }) {
                    return found
                }
                if let id = modelId { return effectsTable.byId[id] }
                return nil
            }()
            let cat = categoryForEffect(name: modelName ?? def?.name, id: modelId ?? def?.id)
            let isUnknown = (def == nil && (modelName == nil || modelName?.isEmpty == true))
            let isUnread = fx["unread"]?.boolValue == true
            let isOn = fx["on"]?.boolValue == true
            let title = modelName ?? def?.name ?? (modelId.map { "Unknown #\($0)" } ?? "Unknown")
            let sub = isUnread ? "Unread" : (isUnknown ? "Newer firmware?" : (isOn ? "On" : "Bypassed"))
            blocks.append(LibraryOfflineChainBlock(
                key: stage,
                label: stage.label,
                category: cat,
                on: isOn,
                empty: false,
                unknown: isUnknown,
                unread: isUnread,
                title: title,
                sub: sub
            ))
        }

        addFX(.pre1)
        addFX(.pre2)

        // Capture
        let cap = p["capture"]
        let capSource = cap?["source"]?.stringValue ?? "unknown"
        blocks.append(LibraryOfflineChainBlock(
            key: .capture,
            label: LibraryStageKey.capture.label,
            category: "Capture",
            on: cap?["on"]?.boolValue == true,
            empty: false,
            unknown: false,
            unread: false,
            title: cap?["name"]?.stringValue ?? "No Capture",
            sub: capSource != "unknown" ? capSource : ""
        ))

        // Cab / IR
        let cab = p["cab"]
        let cabSource = cab?["source"]?.stringValue ?? "unknown"
        let cabSub: String = {
            if let mic = cab?["mic"]?.stringValue, !mic.isEmpty {
                if let pos = cab?["position"]?.intValue { return "\(mic) · Pos \(pos)" }
                return mic
            }
            return cabSource != "unknown" ? cabSource : ""
        }()
        blocks.append(LibraryOfflineChainBlock(
            key: .cab,
            label: LibraryStageKey.cab.label,
            category: "Cab",
            on: cab?["on"]?.boolValue == true,
            empty: false,
            unknown: false,
            unread: false,
            title: cab?["name"]?.stringValue ?? "No Cab / IR",
            sub: cabSub
        ))

        addFX(.post1)
        addFX(.post2)
        addFX(.post3)

        return blocks
    }

    public static func inspectOfflineBlock(
        presetDoc: JSONValue,
        stage: LibraryStageKey,
        effectsTable: PresetEffectTable = NanoPresetChecker.shared.effects
    ) -> LibraryOfflineBlockDetail {
        let p = presetDoc["preset"] ?? presetDoc

        switch stage {
        case .gate:
            let g = p["gate"]
            let on = g?["on"]?.boolValue == true
            let rows = [
                LibraryOfflineBlockRow(label: "State", value: on ? "On" : "Bypassed"),
                LibraryOfflineBlockRow(label: "Reduction", value: formatParamValue(g?["reduction"]), raw: rawString(g?["reduction"])),
            ]
            return LibraryOfflineBlockDetail(
                key: .gate, label: stage.label, title: "Noise Gate", category: "Gate",
                on: on, empty: false, unread: false, unknown: false, cloudUUID: nil,
                rows: rows, notes: []
            )

        case .capture:
            let cap = p["capture"]
            let amp = p["amp"]
            let on = cap?["on"]?.boolValue == true
            let cloudId = normalizedCloudUUID(cap?["cloudId"]?.stringValue)
            var rows: [LibraryOfflineBlockRow] = [
                LibraryOfflineBlockRow(label: "State", value: on ? "On" : "Bypassed"),
                LibraryOfflineBlockRow(label: "Capture", value: cap?["name"]?.stringValue ?? "—"),
                LibraryOfflineBlockRow(label: "Source", value: cap?["source"]?.stringValue ?? "unknown"),
            ]
            if let author = cap?["author"]?.stringValue, !author.isEmpty {
                rows.append(LibraryOfflineBlockRow(label: "Author", value: author))
            }
            if let slotHint = cap?["slotHint"]?.intValue {
                rows.append(LibraryOfflineBlockRow(label: "Slot hint", value: "Slot \(slotHint)"))
            }
            if let cloudId {
                rows.append(LibraryOfflineBlockRow(label: "Cortex Cloud ID", value: cloudId, mono: true))
            }
            if let hash = cap?["hash"]?.stringValue, !hash.isEmpty {
                rows.append(LibraryOfflineBlockRow(label: "Hash", value: hash, mono: true))
            }
            rows.append(LibraryOfflineBlockRow(label: "Volume", value: formatParamValue(cap?["volume"]), raw: rawString(cap?["volume"])))
            for (k, lbl) in [("gain", "Gain"), ("bass", "Bass"), ("mid", "Mid"), ("treble", "Treble"), ("level", "Level")] {
                let entry = amp?[k]
                rows.append(LibraryOfflineBlockRow(label: "Amp \(lbl)", value: formatParamValue(entry), raw: rawString(entry)))
            }
            return LibraryOfflineBlockDetail(
                key: .capture, label: stage.label, title: cap?["name"]?.stringValue ?? "Capture & Amp",
                category: "Capture", on: on, empty: false, unread: false, unknown: false,
                cloudUUID: cloudId, rows: rows, notes: []
            )

        case .cab:
            let cab = p["cab"]
            let on = cab?["on"]?.boolValue == true
            var rows: [LibraryOfflineBlockRow] = [
                LibraryOfflineBlockRow(label: "State", value: on ? "On" : "Bypassed"),
                LibraryOfflineBlockRow(label: "Cab / IR", value: cab?["name"]?.stringValue ?? "—"),
                LibraryOfflineBlockRow(label: "Source", value: cab?["source"]?.stringValue ?? "unknown"),
            ]
            if let mic = cab?["mic"]?.stringValue, !mic.isEmpty {
                rows.append(LibraryOfflineBlockRow(label: "Microphone", value: mic))
            }
            if let pos = cab?["position"]?.intValue {
                rows.append(LibraryOfflineBlockRow(label: "Mic Position", value: "\(pos)"))
            }
            if let slotHint = cab?["slotHint"]?.intValue {
                rows.append(LibraryOfflineBlockRow(label: "Slot hint", value: "Slot \(slotHint)"))
            }
            let toneUnread = cab?["x-toneUnread"]?.boolValue == true   // its level and filters are placeholders
            for (key, label) in [("level", "Level"), ("highPass", "High Pass"), ("lowPass", "Low Pass")] {
                rows.append(LibraryOfflineBlockRow(
                    label: label,
                    value: toneUnread ? "Unread" : formatParamValue(cab?[key]),
                    raw: toneUnread ? nil : rawString(cab?[key])
                ))
            }
            return LibraryOfflineBlockDetail(
                key: .cab, label: stage.label, title: cab?["name"]?.stringValue ?? "Cab / IR",
                category: "Cab", on: on, empty: false, unread: false, unknown: false,
                cloudUUID: nil, rows: rows,
                notes: toneUnread ? ["The pedal did not report the level and filters when this was saved; importing keeps the pedal’s own values."] : []
            )

        case .pre1, .pre2, .post1, .post2, .post3:
            guard let fx = p["effects"]?[stage.rawValue], fx != .null else {
                return LibraryOfflineBlockDetail(
                    key: stage, label: stage.label, title: "Empty Slot", category: "None",
                    on: false, empty: true, unread: false, unknown: false, cloudUUID: nil,
                    rows: [LibraryOfflineBlockRow(label: "State", value: "No effect assigned")],
                    notes: []
                )
            }
            let modelName = fx["model"]?.stringValue
            let modelId = fx["id"]?.intValue
            let def: PresetEffectTable.Effect? = {
                if let m = modelName, let found = effectsTable.byName[m] ?? effectsTable.effects.first(where: { $0.name.caseInsensitiveCompare(m) == .orderedSame }) {
                    return found
                }
                if let id = modelId { return effectsTable.byId[id] }
                return nil
            }()
            let cat = categoryForEffect(name: modelName ?? def?.name, id: modelId ?? def?.id)
            let isOn = fx["on"]?.boolValue == true
            let isUnread = fx["unread"]?.boolValue == true
            let isUnknown = (def == nil && (modelName == nil || modelName?.isEmpty == true))
            let title = modelName ?? def?.name ?? (modelId.map { "Unknown Effect #\($0)" } ?? "Unknown Effect")

            var rows: [LibraryOfflineBlockRow] = [
                LibraryOfflineBlockRow(label: "State", value: isOn ? "On" : "Bypassed"),
                LibraryOfflineBlockRow(label: "Category", value: cat),
            ]
            if let id = modelId {
                rows.append(LibraryOfflineBlockRow(label: "Model ID", value: "\(id)"))
            }
            var notes: [String] = []
            if isUnknown {
                notes.append("This effect ID is from a newer firmware and is unknown to this editor version.")
            }
            if isUnread {
                notes.append("Parameters were not read when exported (switched-off effects are never queried on the pedal).")
            } else if let params = fx["params"]?.objectValue {
                let orderedNames = def?.params.map(\.name) ?? []
                var seen = Set<String>()
                for name in orderedNames + params.keys.sorted() {
                    if seen.contains(name) { continue }
                    guard let entry = params[name] else { continue }
                    seen.insert(name)
                    rows.append(LibraryOfflineBlockRow(
                        label: name,
                        value: formatParamValue(entry),
                        raw: rawString(entry)
                    ))
                }
            }
            return LibraryOfflineBlockDetail(
                key: stage, label: stage.label, title: title, category: cat,
                on: isOn, empty: false, unread: isUnread, unknown: isUnknown,
                cloudUUID: nil, rows: rows, notes: notes
            )
        }
    }

    public static func computeLoudnessNotices(
        plan: PresetImportPlan,
        currentAmpLevelRaw: Int,
        currentCaptureVolumeDb: Double,
        currentCabLevelDb: Double,
        cabLevelKnown: Bool,
        safety: LibraryLoudnessSafety = .standard
    ) -> [String] {
        let eps = 1e-6
        func round1(_ n: Double) -> Double { (n * 10).rounded() / 10 }
        func fmtDb(_ n: Double) -> String { n >= 0 ? String(format: "+%.1f dB", n) : String(format: "%.1f dB", n) }

        var notices: [String] = []
        let curLevel = round1(Double(currentAmpLevelRaw) / 25.5)
        let nextLevel = round1(Double(plan.ampRaw[.level] ?? 0) / 25.5)
        if nextLevel > curLevel + safety.ampLevelStep + eps {
            notices.append("Loudness change: Amp Level rises from \(String(format: "%.1f", curLevel)) to \(String(format: "%.1f", nextLevel)).")
        }

        let curVol = round1(currentCaptureVolumeDb)
        let nextVol = round1(Capture.rawToDb(plan.captureVolumeRaw))
        if nextVol > curVol + safety.captureVolumeDbStep + eps || (nextVol > safety.captureVolumeDbMax + eps && nextVol > curVol + eps) {
            notices.append("Loudness change: Capture volume rises from \(fmtDb(curVol)) to \(fmtDb(nextVol)).")
        }

        if cabLevelKnown && plan.applyCabTone {
            let curCab = round1(currentCabLevelDb)
            let nextCab = round1(Cab.levelNormalizedToDb(Double(plan.cabLevelNorm)))
            if nextCab > curCab + safety.cabLevelDbStep + eps || (nextCab > safety.cabLevelDbMax + eps && nextCab > curCab + eps) {
                notices.append("Loudness change: Cab level rises from \(fmtDb(curCab)) to \(fmtDb(nextCab)).")
            }
        }
        return notices
    }
}
