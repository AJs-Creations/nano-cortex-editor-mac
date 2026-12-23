// Phase B: Muted 64-preset backup state machine, manifest/recovery validator,
// pedal section & nano-backup document builder (format/backup.schema.json).
//
// Headless and UI-free inside NanoCore for full Mac/Electron/future-iOS parity.
//
// Real-pedal safety invariants (all enforced here):
//   1. Pre-flight blocks when disconnected, firstRead/positions unknown, unsaved edits exist,
//      another pedal operation/audition is running, or Mute Guitar Output is unreadable.
//   2. Reads fresh full metadata list (64 presets, 25+ capture slots, 5+ cab slots; authoritative
//      emptyPresetEntry bytes, NEVER preset name "Empty") and full library (type 77) first.
//   3. Persists crash-safe recovery marker before muting; if cached Mute is ON, STILL confirms
//      via fresh post-write/fresh type-65 -> type-66 readback (exact field 16 === 1; rejects
//      nonzero != 1). If !originalMuteOutput, writes type 67 field 13 = 1 and requires exact
//      fresh type-66 field 16 === 1 strictly after write completion. Aborts with ZERO preset
//      switches if unconfirmed, and never clears the recovery marker unless a fresh post-write
//      readback genuinely confirmed field 16 === 0.
//   4. Scans ONLY non-empty presets (never switches to empty slots even if hidden leftovers exist);
//      reuses origin preset settled state first when non-empty to avoid an extra switch; NEVER
//      queries bypassed FX slots via type 137; switched-off unread FX count as status: "ok"
//      while recorded transparently in bypassedUnreadSlots.
//   5. Any checkpoint write failure or unexpected error during scan STILL runs pedal cleanup
//      (origin restore + mute restore).
//   6. Returns to origin preset ONLY when origin was non-empty (skips reloading empty origin).
//      Restores Mute OFF and claims success ONLY if origin restore actually succeeded AND
//      originalMuteOutput is a known Bool, confirmed via fresh post-write type-66 field 16 === 0.
//      Keeps the recovery marker active whenever Mute could not be confirmed back to original.

import Foundation

// MARK: - Constants & Enums

public enum BackupPhase: String, Equatable, Sendable {
    case idle = "IDLE"
    case precheck = "PRECHECK"
    case readListAndLibrary = "READ_LIST_AND_LIBRARY"
    case muteOutput = "MUTE_OUTPUT"
    case scanPresets = "SCAN_PRESETS"
    case restoreOriginAndMute = "RESTORE_ORIGIN_AND_MUTE"
    case done = "DONE"
    case partial = "PARTIAL"
    case interrupted = "INTERRUPTED"
    case cancelled = "CANCELLED"
    case failed = "FAILED"
}

public enum BackupPresetStatus: String, Codable, Equatable, Sendable {
    case ok
    case empty
    case partial
    case failed
}

public enum BackupManifestState: String, Codable, Equatable, Sendable, CaseIterable {
    case inProgress = "in_progress"
    case complete
    case partial
    case cancelled
    case interrupted
    case failed

    public var isFinalized: Bool { self != .inProgress }
}

public enum BackupInterruptedState: String, Codable, Equatable, Sendable, CaseIterable {
    case inProgress = "in_progress"
    case interrupted
    case muteUnrestored = "mute_unrestored"
}

public enum BackupPreflightCode: String, Equatable, Sendable {
    case disconnected
    case busy
    case listUnknown = "list_unknown"
    case dirty
    case muteUnreadable = "mute_unreadable"
    case unresolvedRecovery = "unresolved_recovery"
}

// MARK: - Manifest & Recovery Marker Models (shared byte-compatible schema with Electron)

public struct BackupCounts: Codable, Equatable, Sendable {
    public var ok: Int
    public var empty: Int
    public var partial: Int
    public var failed: Int

    public init(ok: Int = 0, empty: Int = 0, partial: Int = 0, failed: Int = 0) {
        self.ok = max(0, ok)
        self.empty = max(0, empty)
        self.partial = max(0, partial)
        self.failed = max(0, failed)
    }
}

public struct BackupBypassedUnreadEntry: Codable, Equatable, Sendable {
    public var preset: Int
    public var slots: [String]

    public init(preset: Int, slots: [String]) {
        self.preset = preset
        self.slots = slots
    }
}

public struct BackupErrorEntry: Codable, Equatable, Sendable {
    public var preset: Int?
    public var message: String

    public init(preset: Int?, message: String) {
        self.preset = preset
        self.message = message
    }

    private enum CodingKeys: String, CodingKey {
        case preset, message
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(preset, forKey: .preset)
        try c.encode(message, forKey: .message)
    }
}

public struct BackupManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var backupId: String
    public var state: BackupManifestState
    public var inProgress: Bool
    public var interrupted: Bool
    public var incomplete: Bool
    public var startedAt: String
    public var finishedAt: String?
    public var originPreset: Int?
    public var originSkippedEmpty: Bool
    public var originalMuteOutput: Bool?
    public var muteConfirmed: Bool
    public var muteWasForcedOn: Bool
    public var muteRestored: Bool
    public var relinkedWarningShown: Bool
    public var recoveryDismissed: Bool
    public var lastCompletedPreset: Int?
    public var counts: BackupCounts
    public var bypassedUnreadSlots: [BackupBypassedUnreadEntry]
    public var errors: [BackupErrorEntry]
    public var backupSha256: String?
    public var appVersion: String?
    public var firmware: String?

    public init(
        schemaVersion: Int = BackupManifest.currentSchemaVersion,
        backupId: String = "",
        state: BackupManifestState = .inProgress,
        inProgress: Bool = true,
        interrupted: Bool = false,
        incomplete: Bool = true,
        startedAt: String,
        finishedAt: String? = nil,
        originPreset: Int? = nil,
        originSkippedEmpty: Bool = false,
        originalMuteOutput: Bool? = nil,
        muteConfirmed: Bool = false,
        muteWasForcedOn: Bool = false,
        muteRestored: Bool = false,
        relinkedWarningShown: Bool = true,
        recoveryDismissed: Bool = false,
        lastCompletedPreset: Int? = nil,
        counts: BackupCounts = BackupCounts(),
        bypassedUnreadSlots: [BackupBypassedUnreadEntry] = [],
        errors: [BackupErrorEntry] = [],
        backupSha256: String? = nil,
        appVersion: String? = nil,
        firmware: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.backupId = backupId
        self.state = state
        self.inProgress = inProgress
        self.interrupted = interrupted
        self.incomplete = incomplete
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.originPreset = originPreset
        self.originSkippedEmpty = originSkippedEmpty
        self.originalMuteOutput = originalMuteOutput
        self.muteConfirmed = muteConfirmed
        self.muteWasForcedOn = muteWasForcedOn
        self.muteRestored = muteRestored
        self.relinkedWarningShown = relinkedWarningShown
        self.recoveryDismissed = recoveryDismissed
        self.lastCompletedPreset = lastCompletedPreset
        self.counts = counts
        self.bypassedUnreadSlots = bypassedUnreadSlots
        self.errors = errors
        self.backupSha256 = backupSha256
        self.appVersion = appVersion
        self.firmware = firmware
    }

    public var isFinalized: Bool {
        !inProgress && state.isFinalized
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, backupId, state, inProgress, interrupted, incomplete
        case startedAt, finishedAt, originPreset, originSkippedEmpty
        case originalMuteOutput, muteConfirmed, muteWasForcedOn, muteRestored
        case relinkedWarningShown, recoveryDismissed, lastCompletedPreset
        case counts, bypassedUnreadSlots, errors, backupSha256, appVersion, firmware
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(backupId, forKey: .backupId)
        try c.encode(state, forKey: .state)
        try c.encode(inProgress, forKey: .inProgress)
        try c.encode(interrupted, forKey: .interrupted)
        try c.encode(incomplete, forKey: .incomplete)
        try c.encode(startedAt, forKey: .startedAt)
        try c.encode(finishedAt, forKey: .finishedAt)
        try c.encode(originPreset, forKey: .originPreset)
        try c.encode(originSkippedEmpty, forKey: .originSkippedEmpty)
        try c.encode(originalMuteOutput, forKey: .originalMuteOutput)
        try c.encode(muteConfirmed, forKey: .muteConfirmed)
        try c.encode(muteWasForcedOn, forKey: .muteWasForcedOn)
        try c.encode(muteRestored, forKey: .muteRestored)
        try c.encode(relinkedWarningShown, forKey: .relinkedWarningShown)
        try c.encode(recoveryDismissed, forKey: .recoveryDismissed)
        try c.encode(lastCompletedPreset, forKey: .lastCompletedPreset)
        try c.encode(counts, forKey: .counts)
        try c.encode(bypassedUnreadSlots, forKey: .bypassedUnreadSlots)
        try c.encode(errors, forKey: .errors)
        try c.encode(backupSha256, forKey: .backupSha256)
        try c.encode(appVersion, forKey: .appVersion)
        try c.encode(firmware, forKey: .firmware)
    }
}

public struct BackupInterruptedMarker: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var backupId: String
    public var state: BackupInterruptedState
    public var startedAt: String
    public var updatedAt: String
    public var originPreset: Int?
    public var originSkippedEmpty: Bool
    /// Strictly `Bool?`: `nil` means unknown, so recovery UI MUST disable and guard Restore (zero mute writes).
    public var originalMuteOutput: Bool?
    public var muteConfirmed: Bool
    public var muteWasForcedOn: Bool
    public var muteRestored: Bool
    public var lastCompletedPreset: Int?
    public var reason: String

    public init(
        schemaVersion: Int = BackupManifest.currentSchemaVersion,
        backupId: String,
        state: BackupInterruptedState,
        startedAt: String,
        updatedAt: String,
        originPreset: Int? = nil,
        originSkippedEmpty: Bool = false,
        originalMuteOutput: Bool? = nil,
        muteConfirmed: Bool = false,
        muteWasForcedOn: Bool = false,
        muteRestored: Bool = false,
        lastCompletedPreset: Int? = nil,
        reason: String = ""
    ) {
        self.schemaVersion = schemaVersion
        self.backupId = backupId
        self.state = state
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.originPreset = originPreset
        self.originSkippedEmpty = originSkippedEmpty
        self.originalMuteOutput = originalMuteOutput
        self.muteConfirmed = muteConfirmed
        self.muteWasForcedOn = muteWasForcedOn
        self.muteRestored = muteRestored
        self.lastCompletedPreset = lastCompletedPreset
        self.reason = reason
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, backupId, state, startedAt, updatedAt
        case originPreset, originSkippedEmpty, originalMuteOutput
        case muteConfirmed, muteWasForcedOn, muteRestored, lastCompletedPreset, reason
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(backupId, forKey: .backupId)
        try c.encode(state, forKey: .state)
        try c.encode(startedAt, forKey: .startedAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(originPreset, forKey: .originPreset)
        try c.encode(originSkippedEmpty, forKey: .originSkippedEmpty)
        try c.encode(originalMuteOutput, forKey: .originalMuteOutput)
        try c.encode(muteConfirmed, forKey: .muteConfirmed)
        try c.encode(muteWasForcedOn, forKey: .muteWasForcedOn)
        try c.encode(muteRestored, forKey: .muteRestored)
        try c.encode(lastCompletedPreset, forKey: .lastCompletedPreset)
        try c.encode(reason, forKey: .reason)
    }
}

// MARK: - Manifest & Backup ID Validation

public enum BackupManifestValidator {
    private static let backupIDPattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\A\\d{4}-\\d{2}-\\d{2}-\\d{6}(?:-\\d{2})?\\z")
    }()
    private static let sha256Pattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\A[0-9a-f]{64}\\z")
    }()
    private static let validSlotNames: Set<String> = Set(NanoPresetChecker.slots)

    public static func isValidBackupID(_ value: String) -> Bool {
        guard !value.isEmpty, !value.contains("\n"), !value.contains("\r"), !value.contains("\0") else {
            return false
        }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return backupIDPattern.firstMatch(in: value, range: range) != nil
    }

    public static func isValidSHA256(_ value: String?) -> Bool {
        guard let value else { return false }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return sha256Pattern.firstMatch(in: value, range: range) != nil
    }

    public static func formatBackupID(date: Date = Date(), timeZone: TimeZone = .current) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d-%02d-%02d-%02d%02d%02d",
            c.year ?? 2026, c.month ?? 1, c.day ?? 1,
            c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }

    public static func formatISO8601(_ date: Date = Date()) -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        return fmt.string(from: date)
    }

    /// Strict shape validator for an existing `manifest.json` read from disk.
    /// NEVER defaults `{}` or malformed/incomplete JSON into `inProgress: true`!
    public static func isValidExistingManifestShape(_ parsed: JSONValue, expectedBackupID: String) -> Bool {
        guard case .object(let obj) = parsed else { return false }
        guard obj["schemaVersion"]?.intValue == BackupManifest.currentSchemaVersion else { return false }
        guard obj["backupId"]?.stringValue == expectedBackupID else { return false }
        guard let stateStr = obj["state"]?.stringValue,
              let state = BackupManifestState(rawValue: stateStr) else {
            return false
        }
        guard let inProg = obj["inProgress"]?.boolValue else { return false }
        if state == .inProgress && !inProg { return false }
        if state != .inProgress && inProg { return false }
        // Optional fields that, if present and non-null, must have the right JSON type.
        if let shaVal = obj["backupSha256"], shaVal != .null {
            guard let s = shaVal.stringValue, isValidSHA256(s) else { return false }
        }
        if let muteVal = obj["originalMuteOutput"], muteVal != .null {
            guard muteVal.boolValue != nil else { return false }
        }
        return true
    }

    /// Parses and sanitizes an already-shape-validated `manifest.json` `JSONValue`.
    public static func parseExistingManifest(_ parsed: JSONValue, expectedBackupID: String, now: Date = Date()) -> BackupManifest? {
        guard isValidExistingManifestShape(parsed, expectedBackupID: expectedBackupID) else { return nil }
        return sanitizeManifest(from: parsed, backupID: expectedBackupID, now: now)
    }

    public static func sanitizeManifest(from json: JSONValue, backupID: String, now: Date = Date()) -> BackupManifest {
        guard case .object(let obj) = json else {
            return sanitizeManifest(BackupManifest(backupId: backupID, startedAt: formatISO8601(now)), backupID: backupID, now: now)
        }
        let state = obj["state"]?.stringValue.flatMap(BackupManifestState.init(rawValue:)) ?? .inProgress
        let nowIso = formatISO8601(now)
        let startedAt = sanitizeIso(obj["startedAt"]?.stringValue) ?? nowIso
        let finishedAt = sanitizeIso(obj["finishedAt"]?.stringValue)
        let originPreset = sanitizeSlotNum(obj["originPreset"]?.intValue)
        let lastCompletedPreset = sanitizeSlotNum(obj["lastCompletedPreset"]?.intValue)
        let originalMuteOutput = obj["originalMuteOutput"]?.boolValue
        let sha = obj["backupSha256"]?.stringValue.flatMap { isValidSHA256($0) ? $0 : nil }

        let countsObj = obj["counts"]?.objectValue ?? [:]
        let counts = BackupCounts(
            ok: max(0, countsObj["ok"]?.intValue ?? 0),
            empty: max(0, countsObj["empty"]?.intValue ?? 0),
            partial: max(0, countsObj["partial"]?.intValue ?? 0),
            failed: max(0, countsObj["failed"]?.intValue ?? 0)
        )

        var bypassed: [BackupBypassedUnreadEntry] = []
        if let arr = obj["bypassedUnreadSlots"]?.arrayValue {
            for item in arr.prefix(64) {
                guard let preset = sanitizeSlotNum(item["preset"]?.intValue),
                      let slotsArr = item["slots"]?.arrayValue else { continue }
                let slots = Array(slotsArr.compactMap(\.stringValue).filter { validSlotNames.contains($0) }.prefix(5))
                if !slots.isEmpty { bypassed.append(BackupBypassedUnreadEntry(preset: preset, slots: slots)) }
            }
        }

        var errors: [BackupErrorEntry] = []
        if let arr = obj["errors"]?.arrayValue {
            for item in arr.prefix(128) {
                let msg = String((item["message"]?.stringValue ?? "").prefix(500))
                if !msg.isEmpty {
                    errors.append(BackupErrorEntry(preset: sanitizeSlotNum(item["preset"]?.intValue), message: msg))
                }
            }
        }

        let appVersion = trimLimited(obj["appVersion"]?.stringValue, limit: 40)
        let firmware = trimLimited(obj["firmware"]?.stringValue, limit: 64)

        return BackupManifest(
            schemaVersion: BackupManifest.currentSchemaVersion,
            backupId: backupID,
            state: state,
            inProgress: state == .inProgress,
            interrupted: obj["interrupted"]?.boolValue ?? false,
            incomplete: obj["incomplete"]?.boolValue ?? false,
            startedAt: startedAt,
            finishedAt: finishedAt,
            originPreset: originPreset,
            originSkippedEmpty: obj["originSkippedEmpty"]?.boolValue ?? false,
            originalMuteOutput: originalMuteOutput,
            muteConfirmed: obj["muteConfirmed"]?.boolValue ?? false,
            muteWasForcedOn: obj["muteWasForcedOn"]?.boolValue ?? false,
            muteRestored: obj["muteRestored"]?.boolValue ?? false,
            relinkedWarningShown: obj["relinkedWarningShown"]?.boolValue ?? false,
            recoveryDismissed: obj["recoveryDismissed"]?.boolValue ?? false,
            lastCompletedPreset: lastCompletedPreset,
            counts: counts,
            bypassedUnreadSlots: bypassed,
            errors: errors,
            backupSha256: sha,
            appVersion: appVersion,
            firmware: firmware
        )
    }

    public static func sanitizeManifest(_ raw: BackupManifest, backupID: String, now: Date = Date()) -> BackupManifest {
        let nowIso = formatISO8601(now)
        let bypassed = raw.bypassedUnreadSlots.prefix(64).compactMap { entry -> BackupBypassedUnreadEntry? in
            guard let preset = sanitizeSlotNum(entry.preset) else { return nil }
            let slots = Array(entry.slots.filter { validSlotNames.contains($0) }.prefix(5))
            return slots.isEmpty ? nil : BackupBypassedUnreadEntry(preset: preset, slots: slots)
        }
        let errors = raw.errors.prefix(128).compactMap { entry -> BackupErrorEntry? in
            let msg = String(entry.message.prefix(500))
            return msg.isEmpty ? nil : BackupErrorEntry(preset: sanitizeSlotNum(entry.preset), message: msg)
        }
        return BackupManifest(
            schemaVersion: BackupManifest.currentSchemaVersion,
            backupId: backupID,
            state: raw.state,
            inProgress: raw.state == .inProgress,
            interrupted: raw.interrupted,
            incomplete: raw.incomplete,
            startedAt: sanitizeIso(raw.startedAt) ?? nowIso,
            finishedAt: sanitizeIso(raw.finishedAt),
            originPreset: sanitizeSlotNum(raw.originPreset),
            originSkippedEmpty: raw.originSkippedEmpty,
            originalMuteOutput: raw.originalMuteOutput,
            muteConfirmed: raw.muteConfirmed,
            muteWasForcedOn: raw.muteWasForcedOn,
            muteRestored: raw.muteRestored,
            relinkedWarningShown: raw.relinkedWarningShown,
            recoveryDismissed: raw.recoveryDismissed,
            lastCompletedPreset: sanitizeSlotNum(raw.lastCompletedPreset),
            counts: BackupCounts(
                ok: max(0, raw.counts.ok),
                empty: max(0, raw.counts.empty),
                partial: max(0, raw.counts.partial),
                failed: max(0, raw.counts.failed)
            ),
            bypassedUnreadSlots: bypassed,
            errors: errors,
            backupSha256: isValidSHA256(raw.backupSha256) ? raw.backupSha256 : nil,
            appVersion: trimLimited(raw.appVersion, limit: 40),
            firmware: trimLimited(raw.firmware, limit: 64)
        )
    }

    public static func sanitizeInterruptedMarker(
        from json: JSONValue,
        fallbackBackupID: String? = nil,
        now: Date = Date()
    ) -> BackupInterruptedMarker? {
        guard case .object(let obj) = json else { return nil }
        let rawID = obj["backupId"]?.stringValue
        let backupID: String
        if let rawID, isValidBackupID(rawID) {
            backupID = rawID
        } else if let fallbackBackupID, isValidBackupID(fallbackBackupID) {
            backupID = fallbackBackupID
        } else {
            return nil
        }
        let nowIso = formatISO8601(now)
        let state = obj["state"]?.stringValue.flatMap(BackupInterruptedState.init(rawValue:)) ?? .interrupted
        return BackupInterruptedMarker(
            schemaVersion: BackupManifest.currentSchemaVersion,
            backupId: backupID,
            state: state,
            startedAt: sanitizeIso(obj["startedAt"]?.stringValue) ?? nowIso,
            updatedAt: sanitizeIso(obj["updatedAt"]?.stringValue) ?? nowIso,
            originPreset: sanitizeSlotNum(obj["originPreset"]?.intValue),
            originSkippedEmpty: obj["originSkippedEmpty"]?.boolValue ?? false,
            // Strictly preserve Bool? — anything non-boolean becomes nil so UI refuses blind restore!
            originalMuteOutput: obj["originalMuteOutput"]?.boolValue,
            muteConfirmed: obj["muteConfirmed"]?.boolValue ?? false,
            muteWasForcedOn: obj["muteWasForcedOn"]?.boolValue ?? false,
            muteRestored: obj["muteRestored"]?.boolValue ?? false,
            lastCompletedPreset: sanitizeSlotNum(obj["lastCompletedPreset"]?.intValue),
            reason: trimLimited(obj["reason"]?.stringValue, limit: 300) ?? ""
        )
    }

    public static func sanitizeInterruptedMarker(
        _ raw: BackupInterruptedMarker,
        fallbackBackupID: String? = nil,
        now: Date = Date()
    ) -> BackupInterruptedMarker? {
        let backupID: String
        if isValidBackupID(raw.backupId) {
            backupID = raw.backupId
        } else if let fallbackBackupID, isValidBackupID(fallbackBackupID) {
            backupID = fallbackBackupID
        } else {
            return nil
        }
        let nowIso = formatISO8601(now)
        return BackupInterruptedMarker(
            schemaVersion: BackupManifest.currentSchemaVersion,
            backupId: backupID,
            state: raw.state,
            startedAt: sanitizeIso(raw.startedAt) ?? nowIso,
            updatedAt: sanitizeIso(raw.updatedAt) ?? nowIso,
            originPreset: sanitizeSlotNum(raw.originPreset),
            originSkippedEmpty: raw.originSkippedEmpty,
            originalMuteOutput: raw.originalMuteOutput,
            muteConfirmed: raw.muteConfirmed,
            muteWasForcedOn: raw.muteWasForcedOn,
            muteRestored: raw.muteRestored,
            lastCompletedPreset: sanitizeSlotNum(raw.lastCompletedPreset),
            reason: trimLimited(raw.reason, limit: 300) ?? ""
        )
    }

    private static func sanitizeIso(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return String(trimmed.prefix(40))
    }

    private static func sanitizeSlotNum(_ value: Int?) -> Int? {
        guard let v = value, (1...64).contains(v) else { return nil }
        return v
    }

    private static func trimLimited(_ value: String?, limit: Int) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return String(trimmed.prefix(limit))
    }
}

// MARK: - Pre-flight, Scan Planning, and Document Building

public struct BackupPreflightInput: Equatable, Sendable {
    public var connected: Bool
    public var busyReason: String?
    public var listReady: Bool
    public var listUnknownReason: String?
    public var dirty: Bool
    public var muteOutput: Bool?
    public var originPreset: Int          // 1...64
    public var emptyPresets: Set<Int>     // 1-based preset numbers (1...64)
    public var unresolvedRecoveryBackupId: String?

    public init(
        connected: Bool,
        busyReason: String? = nil,
        listReady: Bool,
        listUnknownReason: String? = nil,
        dirty: Bool,
        muteOutput: Bool?,
        originPreset: Int,
        emptyPresets: Set<Int>,
        unresolvedRecoveryBackupId: String? = nil
    ) {
        self.connected = connected
        self.busyReason = busyReason
        self.listReady = listReady
        self.listUnknownReason = listUnknownReason
        self.dirty = dirty
        self.muteOutput = muteOutput
        self.originPreset = originPreset
        self.emptyPresets = emptyPresets
        self.unresolvedRecoveryBackupId = unresolvedRecoveryBackupId
    }
}

public struct BackupPreflightResult: Equatable, Sendable {
    public var ok: Bool
    public var code: BackupPreflightCode?
    public var message: String?
    public var originPreset: Int
    public var originalMuteOutput: Bool?
    public var usedCount: Int
    public var emptyCount: Int

    public init(
        ok: Bool,
        code: BackupPreflightCode? = nil,
        message: String? = nil,
        originPreset: Int = 0,
        originalMuteOutput: Bool? = nil,
        usedCount: Int = 0,
        emptyCount: Int = 0
    ) {
        self.ok = ok
        self.code = code
        self.message = message
        self.originPreset = originPreset
        self.originalMuteOutput = originalMuteOutput
        self.usedCount = usedCount
        self.emptyCount = emptyCount
    }
}

public struct BackupScanPlan: Equatable, Sendable {
    public let usedSlots: [Int]       // 1...64 sorted ascending
    public let emptySlots: [Int]      // 1...64 sorted ascending
    public let scanOrder: [Int]       // origin first if non-empty, then remaining usedSlots
    public let originIsEmpty: Bool
}

public struct BackupMuteReadResult: Equatable, Sendable {
    public var ok: Bool
    public var fresh: Bool
    public var confirmed: Bool
    public var reportedRaw: UInt64?
    public var reportedBool: Bool?
    public var error: String?

    public init(
        ok: Bool,
        fresh: Bool,
        confirmed: Bool,
        reportedRaw: UInt64? = nil,
        reportedBool: Bool? = nil,
        error: String? = nil
    ) {
        self.ok = ok
        self.fresh = fresh
        self.confirmed = confirmed
        self.reportedRaw = reportedRaw
        self.reportedBool = reportedBool
        self.error = error
    }
}

public struct BackupProgress: Equatable, Sendable {
    public var phase: BackupPhase
    public var done: Int
    public var total: Int
    public var currentPreset: Int?
    public var presetName: String?
    public var message: String
    public var muteStatus: String?

    public init(
        phase: BackupPhase,
        done: Int = 0,
        total: Int = 0,
        currentPreset: Int? = nil,
        presetName: String? = nil,
        message: String = "",
        muteStatus: String? = nil
    ) {
        self.phase = phase
        self.done = done
        self.total = total
        self.currentPreset = currentPreset
        self.presetName = presetName
        self.message = message
        self.muteStatus = muteStatus
    }
}

public struct BackupPresetEntry: Equatable, Sendable {
    public var number: Int
    public var status: BackupPresetStatus
    public var preset: JSONValue?

    public init(number: Int, status: BackupPresetStatus, preset: JSONValue?) {
        self.number = number
        self.status = status
        self.preset = preset
    }
}

public struct BackupCabMicInfo: Equatable, Sendable {
    public var mic: String
    public var position: Int

    public init(mic: String, position: Int) {
        self.mic = mic
        self.position = position
    }
}

public struct BackupPedalData: Equatable, Sendable {
    public var footswitches: [String: Int?] // IA, IB, IIA, IIB -> 1...64 or nil
    public var captureNames: [Int: String]  // 1...25 -> name
    public var irNames: [Int: String]       // 1...5 -> name
    public var library: Library?
    public var cabSlotMics: [Int: BackupCabMicInfo]
    public var captureCloudIds: [Int: String]

    public init(
        footswitches: [String: Int?] = ["IA": nil, "IB": nil, "IIA": nil, "IIB": nil],
        captureNames: [Int: String] = [:],
        irNames: [Int: String] = [:],
        library: Library? = nil,
        cabSlotMics: [Int: BackupCabMicInfo] = [:],
        captureCloudIds: [Int: String] = [:]
    ) {
        self.footswitches = footswitches
        self.captureNames = captureNames
        self.irNames = irNames
        self.library = library
        self.cabSlotMics = cabSlotMics
        self.captureCloudIds = captureCloudIds
    }
}

public struct BackupBuiltDocument: Equatable, Sendable {
    public let json: String
    public let data: Data
    public let complete: Bool
}

public enum BackupPlan {
    public static let cabRelinkWarning =
        "Loading or saving a preset whose cab slot differs from what it was saved with (for example, Preset 1 or an unlinked cab slot -1) can cause the Nano Cortex firmware to normalize or relink that preset’s cab slot (such as -1 → slot 1) or update cab-mic linkage. The preset’s sound stays the same, but its stored cab-slot metadata may change."
    public static let interruptedBannerText =
        "A backup was interrupted — Mute Guitar Output may still be ON. Check or restore Mute before playing."

    public static func checkPreflight(_ input: BackupPreflightInput) -> BackupPreflightResult {
        guard input.connected else {
            return BackupPreflightResult(
                ok: false,
                code: .disconnected,
                message: "Connect your Nano Cortex before backing up."
            )
        }
        if let busy = input.busyReason, !busy.isEmpty {
            return BackupPreflightResult(ok: false, code: .busy, message: busy)
        }
        if let unresolvedId = input.unresolvedRecoveryBackupId, !unresolvedId.isEmpty {
            return BackupPreflightResult(
                ok: false,
                code: .unresolvedRecovery,
                message: "A previous backup (\(unresolvedId)) was interrupted and Mute Guitar Output may still be ON. Restore Mute Output or dismiss the recovery banner before starting a new backup."
            )
        }
        guard input.listReady else {
            return BackupPreflightResult(
                ok: false,
                code: .listUnknown,
                message: input.listUnknownReason
                    ?? "The preset list and positions have not finished reading from the pedal yet. Wait a moment or press Refresh."
            )
        }
        guard !input.dirty else {
            return BackupPreflightResult(
                ok: false,
                code: .dirty,
                message: "Save or discard your unsaved edits first: backing up switches through presets, which would discard unsaved edits."
            )
        }
        guard let muteOutput = input.muteOutput else {
            return BackupPreflightResult(
                ok: false,
                code: .muteUnreadable,
                message: "Mute Guitar Output could not be read from the pedal yet. Wait a moment or open Settings → Device and try again."
            )
        }
        guard (1...64).contains(input.originPreset) else {
            return BackupPreflightResult(
                ok: false,
                code: .listUnknown,
                message: "The currently loaded preset is not known yet. Wait a moment or press Refresh."
            )
        }
        let emptyCount = (1...64).filter { input.emptyPresets.contains($0) }.count
        let usedCount = 64 - emptyCount
        return BackupPreflightResult(
            ok: true,
            originPreset: input.originPreset,
            originalMuteOutput: muteOutput,
            usedCount: usedCount,
            emptyCount: emptyCount
        )
    }

    /// Computes which slots to scan (non-empty only) with origin first when non-empty.
    public static func makeScanPlan(originPreset: Int, emptyPresets: Set<Int>) -> BackupScanPlan {
        var used: [Int] = []
        var empty: [Int] = []
        for n in 1...64 {
            if emptyPresets.contains(n) { empty.append(n) } else { used.append(n) }
        }
        let originIsEmpty = !used.contains(originPreset)
        let scanOrder = originIsEmpty
            ? used
            : [originPreset] + used.filter { $0 != originPreset }
        return BackupScanPlan(usedSlots: used, emptySlots: empty, scanOrder: scanOrder, originIsEmpty: originIsEmpty)
    }

    /// Strictly checks that a mute readback came from a FRESH type-66 reply matching exact field 16 === 0 or 1.
    /// Rejects any nonzero raw value != 1 (such as 2 or 255) and rejects stale/cached replies (`fresh == false`).
    public static func isFreshExactMute(_ result: BackupMuteReadResult?, wantOn: Bool) -> Bool {
        guard let r = result, r.ok, r.fresh else { return false }
        let wantRaw: UInt64 = wantOn ? 1 : 0
        if let raw = r.reportedRaw {
            return raw == wantRaw
        }
        return false
    }

    /// True ONLY when a fresh post-write readback genuinely reported exact field 16 === 0.
    public static func isFreshConfirmedOff(_ result: BackupMuteReadResult?) -> Bool {
        guard let r = result, r.fresh else { return false }
        return r.reportedRaw == 0
    }

    public static func countStatuses(_ entries: [Int: BackupPresetEntry]) -> BackupCounts {
        var c = BackupCounts()
        for entry in entries.values {
            switch entry.status {
            case .ok: c.ok += 1
            case .empty: c.empty += 1
            case .partial: c.partial += 1
            case .failed: c.failed += 1
            }
        }
        return c
    }

    public static func buildDocument(
        appVersion: String?,
        firmware: String?,
        exportedAt: Date,
        pedal: BackupPedalData,
        entries: [Int: BackupPresetEntry]
    ) -> BackupBuiltDocument {
        let sortedEntries = entries.values.sorted { $0.number < $1.number }
        let complete = sortedEntries.count == 64 && sortedEntries.allSatisfy { $0.status == .ok || $0.status == .empty }

        let pedalJSON = buildPedalOrderedJSON(pedal)
        let presetsJSON: [OrderedJSON] = sortedEntries.map { entry in
            let presetVal: OrderedJSON = entry.preset.map(orderedJSON(from:)) ?? .null
            return .object([
                ("number", .int(entry.number)),
                ("status", .string(entry.status.rawValue)),
                ("preset", presetVal),
            ])
        }

        let appVer = appVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fw = firmware?.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = OrderedJSON.object([
            ("app", .string("Nano Cortex Editor")),
            ("appVersion", (appVer?.isEmpty == false ? .string(appVer!) : .null)),
            ("firmware", (fw?.isEmpty == false ? .string(fw!) : .null)),
            ("exportedAt", .string(BackupManifestValidator.formatISO8601(exportedAt))),
        ])

        let root = OrderedJSON.object([
            ("format", .string("nano-backup")),
            ("formatVersion", .string(NanoPresetChecker.version)),
            ("origin", origin),
            ("complete", .bool(complete)),
            ("pedal", pedalJSON),
            ("presets", .array(presetsJSON)),
        ])
        let json = OrderedJSON.render(root) + "\n"
        return BackupBuiltDocument(json: json, data: Data(json.utf8), complete: complete)
    }

    private static func buildPedalOrderedJSON(_ pedal: BackupPedalData) -> OrderedJSON {
        func fsVal(_ key: String) -> OrderedJSON {
            if let v = pedal.footswitches[key] ?? nil, (1...64).contains(v) {
                return .int(v)
            }
            return .null
        }
        let footswitches = OrderedJSON.object([
            ("IA", fsVal("IA")),
            ("IB", fsVal("IB")),
            ("IIA", fsVal("IIA")),
            ("IIB", fsVal("IIB")),
        ])

        let facCaps = pedal.library?.factoryCaptures ?? []
        let usrCaps = pedal.library?.userCaptures ?? []
        let facIRs = pedal.library?.factoryIRs ?? []
        let usrIRs = pedal.library?.userIRs ?? []

        var captureSlots: [OrderedJSON] = []
        for slot in 1...25 {
            guard let rawName = pedal.captureNames[slot]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawName.isEmpty else { continue }
            let facHit = facCaps.first { sameName($0.name, rawName) }
            let usrHit = facHit == nil ? usrCaps.first { sameName($0.name, rawName) } : nil
            let hit = facHit ?? usrHit
            let hash = normHash(hit?.hash)
            let cloudFromHit = hit.flatMap { CaptureText.cloudId($0.description) }
            let cloudId = normUUID(pedal.captureCloudIds[slot] ?? cloudFromHit)
            let source: String = cloudId != nil ? "cloud" : facHit != nil ? "factory" : usrHit != nil ? "pedal" : "unknown"
            let authorTrimmed = hit?.author.trimmingCharacters(in: .whitespacesAndNewlines)
            let author = (authorTrimmed?.isEmpty == false) ? authorTrimmed : nil
            captureSlots.append(.object([
                ("slot", .int(slot)),
                ("source", .string(source)),
                ("name", .string(rawName)),
                ("hash", hash.map(OrderedJSON.string) ?? .null),
                ("cloudId", cloudId.map(OrderedJSON.string) ?? .null),
                ("author", author.map(OrderedJSON.string) ?? .null),
            ]))
        }

        var cabSlots: [OrderedJSON] = []
        for slot in 1...5 {
            guard let rawName = pedal.irNames[slot]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawName.isEmpty else { continue }
            let facHit = facIRs.first { sameName($0.name, rawName) }
            let usrHit = facHit == nil ? usrIRs.first { sameName($0.name, rawName) } : nil
            let source: String = facHit != nil ? "factory" : usrHit != nil ? "pedal" : "unknown"
            var fields: [(String, OrderedJSON)] = [
                ("slot", .int(slot)),
                ("source", .string(source)),
                ("name", .string(rawName)),
                ("cloudId", .null),
            ]
            if source == "factory",
               let mic = pedal.cabSlotMics[slot],
               !mic.mic.isEmpty,
               (1...6).contains(mic.position) {
                fields.append(("mic", .string(mic.mic)))
                fields.append(("position", .int(mic.position)))
            }
            cabSlots.append(.object(fields))
        }

        return .object([
            ("footswitches", footswitches),
            ("captureSlots", .array(captureSlots)),
            ("cabSlots", .array(cabSlots)),
        ])
    }

    static func orderedJSON(from value: JSONValue) -> OrderedJSON {
        switch value {
        case .null: return .null
        case .bool(let b): return .bool(b)
        case .number(let n):
            if n.isFinite, n.rounded(.towardZero) == n, abs(n) < 1e15 {
                return .int(Int(n))
            }
            return .number(n)
        case .string(let s): return .string(s)
        case .array(let arr): return .array(arr.map(orderedJSON(from:)))
        case .object(let dict):
            return .object(dict.keys.sorted().map { ($0, orderedJSON(from: dict[$0]!)) })
        }
    }

    private static func sameName(_ a: String, _ b: String) -> Bool {
        let x = a.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !x.isEmpty && x == b.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func normHash(_ v: String?) -> String? {
        guard let s = v?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              s.count == 64,
              s.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
            return nil
        }
        return s
    }

    private static func normUUID(_ v: String?) -> String? {
        guard let s = v?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), s.count == 36 else {
            return nil
        }
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map(\.count) == [8, 4, 4, 4, 12] else { return nil }
        guard parts.allSatisfy({ p in p.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) }) else {
            return nil
        }
        return s
    }
}

// MARK: - Headless Backup Runner State Machine

public struct BackupTiming: Equatable, Sendable {
    public var muteTimeoutSeconds: TimeInterval
    public var presetTimeoutSeconds: TimeInterval
    public var listTimeoutSeconds: TimeInterval
    public var checkpointEvery: Int

    public init(
        muteTimeoutSeconds: TimeInterval = 3.0,
        presetTimeoutSeconds: TimeInterval = 5.0,
        listTimeoutSeconds: TimeInterval = 10.0,
        checkpointEvery: Int = 4
    ) {
        self.muteTimeoutSeconds = muteTimeoutSeconds
        self.presetTimeoutSeconds = presetTimeoutSeconds
        self.listTimeoutSeconds = listTimeoutSeconds
        self.checkpointEvery = max(1, checkpointEvery)
    }
}

public struct BackupListAndLibraryResult: Sendable {
    public var ok: Bool
    public var error: String?
    public var presetCount: Int
    public var captureSlotCount: Int
    public var cabSlotCount: Int
    public var emptyPresets: Set<Int>       // 1-based preset numbers (1...64)
    public var presetNames: [Int: String]   // 1...64
    public var pedal: BackupPedalData
    public var firmware: String?
    public var listToken: Int
    public var freshDirty: Bool
    public var freshCurrentPreset: Int?

    public init(
        ok: Bool,
        error: String? = nil,
        presetCount: Int = 0,
        captureSlotCount: Int = 0,
        cabSlotCount: Int = 0,
        emptyPresets: Set<Int> = [],
        presetNames: [Int: String] = [:],
        pedal: BackupPedalData = BackupPedalData(),
        firmware: String? = nil,
        listToken: Int = 0,
        freshDirty: Bool = false,
        freshCurrentPreset: Int? = nil
    ) {
        self.ok = ok
        self.error = error
        self.presetCount = presetCount
        self.captureSlotCount = captureSlotCount
        self.cabSlotCount = cabSlotCount
        self.emptyPresets = emptyPresets
        self.presetNames = presetNames
        self.pedal = pedal
        self.firmware = firmware
        self.listToken = listToken
        self.freshDirty = freshDirty
        self.freshCurrentPreset = freshCurrentPreset
    }
}

public struct BackupPresetReadResult: Equatable, Sendable {
    public var ok: Bool
    public var error: String?
    /// The pedal did answer: it refused the change, or stayed on another preset. `error` says which.
    public var refused: Bool
    /// The preset that stayed loaded has unsaved edits, or it could not be read whether it has: no further preset change may go out.
    public var unsavedEdits: Bool

    public init(ok: Bool, error: String? = nil, refused: Bool = false, unsavedEdits: Bool = false) {
        self.unsavedEdits = unsavedEdits
        self.ok = ok
        self.error = error
        self.refused = refused
    }
}

public struct BackupSerializedPreset: Equatable, Sendable {
    public var ok: Bool
    public var error: String?
    public var presetJSON: JSONValue?
    public var status: BackupPresetStatus
    public var bypassedUnreadSlots: [String]
    public var cabSlotMic: (slot: Int, info: BackupCabMicInfo)?

    public static func == (lhs: BackupSerializedPreset, rhs: BackupSerializedPreset) -> Bool {
        lhs.ok == rhs.ok &&
        lhs.error == rhs.error &&
        lhs.presetJSON == rhs.presetJSON &&
        lhs.status == rhs.status &&
        lhs.bypassedUnreadSlots == rhs.bypassedUnreadSlots &&
        lhs.cabSlotMic?.slot == rhs.cabSlotMic?.slot &&
        lhs.cabSlotMic?.info == rhs.cabSlotMic?.info
    }

    public init(
        ok: Bool,
        error: String? = nil,
        presetJSON: JSONValue? = nil,
        status: BackupPresetStatus = .ok,
        bypassedUnreadSlots: [String] = [],
        cabSlotMic: (slot: Int, info: BackupCabMicInfo)? = nil
    ) {
        self.ok = ok
        self.error = error
        self.presetJSON = presetJSON
        self.status = status
        self.bypassedUnreadSlots = bypassedUnreadSlots
        self.cabSlotMic = cabSlotMic
    }
}

public enum BackupMarkerUpdate: Equatable, Sendable {
    case unchanged
    case set(BackupInterruptedMarker)
    case clear
}

public struct BackupStorageCreateResult: Equatable, Sendable {
    public var ok: Bool
    public var backupId: String?
    public var manifest: BackupManifest?
    public var error: String?

    public init(ok: Bool, backupId: String? = nil, manifest: BackupManifest? = nil, error: String? = nil) {
        self.ok = ok
        self.backupId = backupId
        self.manifest = manifest
        self.error = error
    }
}

public struct BackupStorageSaveResult: Equatable, Sendable {
    public var ok: Bool
    public var bytes: Int
    public var sha256: String?
    public var manifest: BackupManifest?
    public var error: String?

    public init(ok: Bool, bytes: Int = 0, sha256: String? = nil, manifest: BackupManifest? = nil, error: String? = nil) {
        self.ok = ok
        self.bytes = bytes
        self.sha256 = sha256
        self.manifest = manifest
        self.error = error
    }
}

public struct BackupPreSwitchCheckResult: Equatable, Sendable {
    public var ok: Bool
    public var code: String?
    public var error: String?

    public init(ok: Bool, code: String? = nil, error: String? = nil) {
        self.ok = ok
        self.code = code
        self.error = error
    }
}

public protocol BackupEnvironment: Sendable {
    func preflightInput() async -> BackupPreflightInput
    func isStillConnected() async -> Bool
    func isListStillValid(token: Int) async -> Bool
    /// Live check that Mute Guitar Output is still confirmed ON (field 16 === 1) during preset scanning.
    func isMuteConfirmedOn() async -> Bool
    /// Live check whether the pedal currently has unsaved edits (dirty).
    func isDirty() async -> Bool
    /// Fresh pre-switch guard verifying the pedal has no unsaved edits and is still on `expectedOrigin` before switching.
    func preSwitchSafetyCheck(expectedOrigin: Int, timeout: TimeInterval) async -> BackupPreSwitchCheckResult
    func currentPresetNumber() async -> Int
    func appVersion() async -> String?
    func stopAudition() async -> Bool
    func readFreshListAndLibrary(timeout: TimeInterval) async -> BackupListAndLibraryResult
    func readFreshMuteOutput(timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult
    func setAndConfirmMuteOutput(_ on: Bool, timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult
    func setAndConfirmMuteOutput(
        _ on: Bool,
        timeout: TimeInterval,
        retries: Int,
        expectedPresetForUnmute: Int?,
        allowDirtyForUnmute: Bool
    ) async -> BackupMuteReadResult
    func loadAndSettlePreset(_ number: Int, timeout: TimeInterval, retries: Int, originRestore: Bool) async -> BackupPresetReadResult
    func settleCurrentPreset(_ number: Int, timeout: TimeInterval, retries: Int) async -> BackupPresetReadResult
    func serializeCurrentPreset(_ number: Int) async -> BackupSerializedPreset
    func createBackupStorage(startedAt: Date, manifest: BackupManifest) async throws -> BackupStorageCreateResult
    func saveBackupStorage(
        backupId: String,
        backupData: Data?,
        manifest: BackupManifest?,
        marker: BackupMarkerUpdate
    ) async throws -> BackupStorageSaveResult
}

public extension BackupEnvironment {
    func setAndConfirmMuteOutput(
        _ on: Bool,
        timeout: TimeInterval,
        retries: Int,
        expectedPresetForUnmute: Int?,
        allowDirtyForUnmute: Bool
    ) async -> BackupMuteReadResult {
        await setAndConfirmMuteOutput(on, timeout: timeout, retries: retries)
    }
}

public struct BackupRunResult: Equatable, Sendable {
    public var ok: Bool
    public var phase: BackupPhase
    public var code: String?
    public var error: String?
    public var backupId: String?
    public var complete: Bool
    public var manifest: BackupManifest?
    public var counts: BackupCounts
    public var bypassedUnreadSlots: [BackupBypassedUnreadEntry]
    public var errors: [BackupErrorEntry]
    public var warnings: [PresetFormatFinding]
    public var originPreset: Int
    public var originRestored: Bool
    public var originSkippedEmpty: Bool
    public var originNote: String?
    public var originRestoreWarning: String?
    public var originalMuteOutput: Bool?
    public var muteConfirmed: Bool
    public var muteWasForcedOn: Bool
    public var muteRestored: Bool
    public var muteRestoreWarning: String?
    public var interruptedMarker: BackupInterruptedMarker?
    public var switchedAny: Bool
    public var bytes: Int

    public init(
        ok: Bool,
        phase: BackupPhase,
        code: String? = nil,
        error: String? = nil,
        backupId: String? = nil,
        complete: Bool = false,
        manifest: BackupManifest? = nil,
        counts: BackupCounts = BackupCounts(),
        bypassedUnreadSlots: [BackupBypassedUnreadEntry] = [],
        errors: [BackupErrorEntry] = [],
        warnings: [PresetFormatFinding] = [],
        originPreset: Int = 0,
        originRestored: Bool = false,
        originSkippedEmpty: Bool = false,
        originNote: String? = nil,
        originRestoreWarning: String? = nil,
        originalMuteOutput: Bool? = nil,
        muteConfirmed: Bool = false,
        muteWasForcedOn: Bool = false,
        muteRestored: Bool = false,
        muteRestoreWarning: String? = nil,
        interruptedMarker: BackupInterruptedMarker? = nil,
        switchedAny: Bool = false,
        bytes: Int = 0
    ) {
        self.ok = ok
        self.phase = phase
        self.code = code
        self.error = error
        self.backupId = backupId
        self.complete = complete
        self.manifest = manifest
        self.counts = counts
        self.bypassedUnreadSlots = bypassedUnreadSlots
        self.errors = errors
        self.warnings = warnings
        self.originPreset = originPreset
        self.originRestored = originRestored
        self.originSkippedEmpty = originSkippedEmpty
        self.originNote = originNote
        self.originRestoreWarning = originRestoreWarning
        self.originalMuteOutput = originalMuteOutput
        self.muteConfirmed = muteConfirmed
        self.muteWasForcedOn = muteWasForcedOn
        self.muteRestored = muteRestored
        self.muteRestoreWarning = muteRestoreWarning
        self.interruptedMarker = interruptedMarker
        self.switchedAny = switchedAny
        self.bytes = bytes
    }
}

public enum BackupRunner {
    public static func run(
        env: any BackupEnvironment,
        checker: NanoPresetChecker = .shared,
        timing: BackupTiming = BackupTiming(),
        now: @Sendable () -> Date = { Date() },
        isCancelRequested: @Sendable () -> Bool = { false },
        onState: @Sendable (BackupPhase) async -> Void = { _ in },
        onProgress: @Sendable (BackupProgress) async -> Void = { _ in }
    ) async -> BackupRunResult {
        let startedDate = now()
        let startedAt = BackupManifestValidator.formatISO8601(startedDate)

        // 1. PRECHECK
        await onState(.precheck)
        let pf = BackupPlan.checkPreflight(await env.preflightInput())
        guard pf.ok, let initialMuteOutput = pf.originalMuteOutput else {
            await onState(.failed)
            return BackupRunResult(
                ok: false,
                phase: .failed,
                code: pf.code?.rawValue ?? "preflight_failed",
                error: pf.message ?? "Backup pre-flight check failed.",
                switchedAny: false
            )
        }
        let stoppedAudition = await env.stopAudition()
        let stillConnAfterAudition = await env.isStillConnected()
        if !stoppedAudition || !stillConnAfterAudition {
            await onState(.failed)
            return BackupRunResult(
                ok: false,
                phase: .failed,
                code: "audition_stop_failed",
                error: "Could not stop the active audition before backing up. Nothing was switched.",
                switchedAny: false
            )
        }

        let originPreset = pf.originPreset
        let appVersion = await env.appVersion()

        // 2. READ_LIST_AND_LIBRARY
        await onState(.readListAndLibrary)
        await onProgress(BackupProgress(
            phase: .readListAndLibrary,
            done: 0,
            total: pf.usedCount,
            message: "Reading 64-preset list, footswitches, and library…",
            muteStatus: initialMuteOutput ? "Mute Guitar Output: already ON" : "Mute Guitar Output: will turn ON before switching"
        ))
        let listRes = await env.readFreshListAndLibrary(timeout: timing.listTimeoutSeconds)
        if !(await env.isStillConnected()) || !listRes.ok {
            await onState(.failed)
            return BackupRunResult(
                ok: false,
                phase: .failed,
                code: "list_read_failed",
                error: listRes.error ?? "Could not read the full 64-preset list and library from the pedal. Nothing was switched.",
                switchedAny: false
            )
        }
        if listRes.presetCount != 64 || listRes.captureSlotCount < 25 || listRes.cabSlotCount < 5 {
            await onState(.failed)
            return BackupRunResult(
                ok: false,
                phase: .failed,
                code: "list_incomplete",
                error: "The pedal returned an incomplete preset/slot list (\(listRes.presetCount) presets, \(listRes.captureSlotCount) capture slots, \(listRes.cabSlotCount) cab slots). Nothing was switched.",
                switchedAny: false
            )
        }
        // P0 (3): Re-verify !dirty and pinned originPreset from the fresh readAll() state before muting or switching!
        if listRes.freshDirty {
            await onState(.failed)
            return BackupRunResult(
                ok: false,
                phase: .failed,
                code: "dirty",
                error: "Unsaved edits appeared on the pedal before backup started. Save or discard edits first; nothing was switched.",
                switchedAny: false
            )
        }
        if let freshPreset = listRes.freshCurrentPreset, freshPreset != originPreset {
            await onState(.failed)
            return BackupRunResult(
                ok: false,
                phase: .failed,
                code: "origin_changed",
                error: "The active preset changed on the pedal (from Preset \(originPreset) to Preset \(freshPreset)) before backup started. Nothing was switched.",
                switchedAny: false
            )
        }

        let listToken = listRes.listToken
        let firmware = listRes.firmware
        let plan = BackupPlan.makeScanPlan(originPreset: originPreset, emptyPresets: listRes.emptyPresets)
        let totalUsed = plan.scanOrder.count

        var entriesByNumber: [Int: BackupPresetEntry] = [:]
        for n in plan.emptySlots {
            entriesByNumber[n] = BackupPresetEntry(number: n, status: .empty, preset: nil)
        }
        var pedalData = listRes.pedal
        var bypassedUnreadSlots: [BackupBypassedUnreadEntry] = []
        var errors: [BackupErrorEntry] = []

        func buildManifest(
            backupId: String = "",
            state: BackupManifestState = .inProgress,
            inProgress: Bool = true,
            interrupted: Bool = false,
            incomplete: Bool = true,
            finishedAt: String? = nil,
            originSkippedEmpty: Bool = false,
            originalMute: Bool? = nil,
            muteConfirmed: Bool = false,
            muteWasForcedOn: Bool = false,
            muteRestored: Bool = false,
            lastCompletedPreset: Int? = nil
        ) -> BackupManifest {
            BackupManifest(
                backupId: backupId,
                state: state,
                inProgress: inProgress,
                interrupted: interrupted,
                incomplete: incomplete,
                startedAt: startedAt,
                finishedAt: finishedAt,
                originPreset: originPreset,
                originSkippedEmpty: originSkippedEmpty,
                originalMuteOutput: originalMute,
                muteConfirmed: muteConfirmed,
                muteWasForcedOn: muteWasForcedOn,
                muteRestored: muteRestored,
                relinkedWarningShown: true,
                recoveryDismissed: false,
                lastCompletedPreset: lastCompletedPreset,
                counts: BackupPlan.countStatuses(entriesByNumber),
                bypassedUnreadSlots: bypassedUnreadSlots,
                errors: errors,
                backupSha256: nil,
                appVersion: appVersion,
                firmware: firmware
            )
        }

        func safeSave(
            backupId: String,
            backupData: Data? = nil,
            manifest: BackupManifest? = nil,
            marker: BackupMarkerUpdate = .unchanged
        ) async -> BackupStorageSaveResult {
            do {
                let res = try await env.saveBackupStorage(
                    backupId: backupId,
                    backupData: backupData,
                    manifest: manifest,
                    marker: marker
                )
                if !res.ok {
                    return BackupStorageSaveResult(ok: false, error: res.error ?? "Could not write backup files to disk.")
                }
                return res
            } catch {
                return BackupStorageSaveResult(ok: false, error: error.localizedDescription)
            }
        }

        // 3. Allocate backup folder & initial manifest before flipping Mute or switching
        let created: BackupStorageCreateResult
        do {
            created = try await env.createBackupStorage(startedAt: startedDate, manifest: buildManifest())
        } catch {
            created = BackupStorageCreateResult(ok: false, error: error.localizedDescription)
        }
        guard created.ok, let backupId = created.backupId else {
            await onState(.failed)
            return BackupRunResult(
                ok: false,
                phase: .failed,
                code: "storage_error",
                error: created.error ?? "Could not create the backup folder in Nano Cortex Library.",
                switchedAny: false
            )
        }

        // 4. MUTE_OUTPUT — ALWAYS perform a fresh pre-backup mute read (type 65 -> type 66 strictly after request)
        // BEFORE locking or persisting `effectiveOriginalMute`! Never trust or persist stale cached ON OR stale cached OFF,
        // and reject nonzero != 1.
        await onState(.muteOutput)
        var muteConfirmed = false
        var muteWasForcedOn = false
        var confirmedOriginalMute: Bool? = nil
        var wroteRecoveryMarker = false

        await onProgress(BackupProgress(
            phase: .muteOutput,
            done: 0,
            total: totalUsed,
            message: "Checking live Mute Guitar Output state on the pedal…",
            muteStatus: "Mute Guitar Output: checking live state…"
        ))
        let freshPreMute = await env.readFreshMuteOutput(timeout: timing.muteTimeoutSeconds, retries: 1)
        if BackupPlan.isFreshExactMute(freshPreMute, wantOn: true) {
            // Pedal is genuinely muted ON right now — keep it ON and NEVER unmute it afterward!
            confirmedOriginalMute = true
            muteConfirmed = true
            muteWasForcedOn = false
            // Persist the freshly confirmed `originalMuteOutput: true` BEFORE scanning presets (never touches any existing marker).
            let confirmedOnSave = await safeSave(
                backupId: backupId,
                manifest: buildManifest(
                    backupId: backupId,
                    originalMute: true,
                    muteConfirmed: true,
                    muteWasForcedOn: false
                ),
                marker: .unchanged
            )
            if !confirmedOnSave.ok {
                await onState(.failed)
                return BackupRunResult(
                    ok: false,
                    phase: .failed,
                    code: "storage_write_failed",
                    error: "Could not persist confirmed mute state before scanning: \(confirmedOnSave.error ?? "write failed"). Nothing was switched.",
                    backupId: backupId,
                    originalMuteOutput: true,
                    muteConfirmed: true,
                    muteWasForcedOn: false,
                    muteRestored: true,
                    switchedAny: false
                )
            }
        } else if BackupPlan.isFreshExactMute(freshPreMute, wantOn: false) {
            // Pedal is genuinely OFF right now — proceed to turn Mute ON and restore OFF afterward.
            confirmedOriginalMute = false
        } else {
            let errMsg = freshPreMute.error
                ?? "Could not freshly read Mute Guitar Output (type 66 field 16 === 0 or 1) from the pedal. Nothing was switched."
            let finishedAt = BackupManifestValidator.formatISO8601(now())
            errors.append(BackupErrorEntry(preset: nil, message: errMsg))
            _ = await safeSave(
                backupId: backupId,
                manifest: buildManifest(
                    backupId: backupId,
                    state: .failed,
                    inProgress: false,
                    interrupted: false,
                    incomplete: true,
                    finishedAt: finishedAt,
                    originalMute: nil,
                    muteConfirmed: false,
                    muteWasForcedOn: false,
                    muteRestored: true
                ),
                // Never clear any earlier unresolved recovery marker on disk!
                marker: .unchanged
            )
            await onState(.failed)
            return BackupRunResult(
                ok: false,
                phase: .failed,
                code: "mute_unconfirmed",
                error: errMsg,
                backupId: backupId,
                errors: errors,
                originPreset: originPreset,
                originalMuteOutput: nil,
                switchedAny: false
            )
        }
        let effectiveOriginalMute = confirmedOriginalMute!

        if !muteConfirmed {
            await onProgress(BackupProgress(
                phase: .muteOutput,
                done: 0,
                total: totalUsed,
                message: "Turning Mute Guitar Output ON and confirming…",
                muteStatus: "Mute Guitar Output: turning ON…"
            ))
            // Persist crash-safe interrupted marker BEFORE sending Mute ON so a crash/disconnect/dropped readback warns the user.
            let preMuteSave = await safeSave(
                backupId: backupId,
                manifest: buildManifest(
                    backupId: backupId,
                    originalMute: effectiveOriginalMute,
                    muteConfirmed: false,
                    muteWasForcedOn: true
                ),
                marker: .set(BackupInterruptedMarker(
                    backupId: backupId,
                    state: .inProgress,
                    startedAt: startedAt,
                    updatedAt: BackupManifestValidator.formatISO8601(now()),
                    originPreset: originPreset,
                    originalMuteOutput: effectiveOriginalMute,
                    muteConfirmed: false,
                    muteWasForcedOn: true,
                    muteRestored: false,
                    lastCompletedPreset: nil,
                    reason: "Backup in progress — Mute Guitar Output was requested ON."
                ))
            )
            if !preMuteSave.ok {
                await onState(.failed)
                return BackupRunResult(
                    ok: false,
                    phase: .failed,
                    code: "storage_write_failed",
                    error: "Could not persist backup safety marker before muting: \(preMuteSave.error ?? "write failed"). Nothing was switched.",
                    backupId: backupId,
                    switchedAny: false
                )
            }
            wroteRecoveryMarker = true

            let muteRes = await env.setAndConfirmMuteOutput(true, timeout: timing.muteTimeoutSeconds, retries: 1)
            let muteOnConfirmed = muteRes.confirmed && BackupPlan.isFreshExactMute(muteRes, wantOn: true)
            if !muteOnConfirmed {
                let errMsg = muteRes.error
                    ?? "Could not confirm Mute Guitar Output ON (type 66 field 16 === 1) from the pedal. Nothing was switched."
                // NEVER clear recovery marker on a stale cached OFF or dropped retry readback!
                // Only clear if a FRESH post-write readback genuinely confirmed field 16 === 0.
                let freshConfirmedOff = (await env.isStillConnected()) && BackupPlan.isFreshConfirmedOff(muteRes)
                let finishedAt = BackupManifestValidator.formatISO8601(now())
                errors.append(BackupErrorEntry(preset: nil, message: errMsg))
                let markerUpdate: BackupMarkerUpdate = freshConfirmedOff ? .clear : .set(BackupInterruptedMarker(
                    backupId: backupId,
                    state: .muteUnrestored,
                    startedAt: startedAt,
                    updatedAt: finishedAt,
                    originPreset: originPreset,
                    originalMuteOutput: effectiveOriginalMute,
                    muteConfirmed: false,
                    muteWasForcedOn: true,
                    muteRestored: false,
                    lastCompletedPreset: nil,
                    reason: errMsg
                ))
                _ = await safeSave(
                    backupId: backupId,
                    manifest: buildManifest(
                        backupId: backupId,
                        state: .failed,
                        inProgress: false,
                        interrupted: !freshConfirmedOff,
                        incomplete: true,
                        finishedAt: finishedAt,
                        originalMute: effectiveOriginalMute,
                        muteConfirmed: false,
                        muteWasForcedOn: !freshConfirmedOff,
                        muteRestored: freshConfirmedOff
                    ),
                    marker: markerUpdate
                )
                await onState(.failed)
                return BackupRunResult(
                    ok: false,
                    phase: .failed,
                    code: "mute_unconfirmed",
                    error: errMsg,
                    backupId: backupId,
                    errors: errors,
                    originPreset: originPreset,
                    originalMuteOutput: effectiveOriginalMute,
                    muteConfirmed: false,
                    muteWasForcedOn: !freshConfirmedOff,
                    muteRestored: freshConfirmedOff,
                    interruptedMarker: { if case .set(let m) = markerUpdate { return m } else { return nil } }(),
                    switchedAny: false
                )
            }

            muteConfirmed = true
            muteWasForcedOn = true
            // Update checkpoint to reflect confirmed Mute ON. If this checkpoint write fails,
            // STILL fall through to RESTORE_ORIGIN_AND_MUTE so we NEVER leave the pedal muted!
            let postMuteSave = await safeSave(
                backupId: backupId,
                manifest: buildManifest(
                    backupId: backupId,
                    originalMute: effectiveOriginalMute,
                    muteConfirmed: true,
                    muteWasForcedOn: true
                ),
                marker: .set(BackupInterruptedMarker(
                    backupId: backupId,
                    state: .inProgress,
                    startedAt: startedAt,
                    updatedAt: BackupManifestValidator.formatISO8601(now()),
                    originPreset: originPreset,
                    originalMuteOutput: effectiveOriginalMute,
                    muteConfirmed: true,
                    muteWasForcedOn: true,
                    muteRestored: false,
                    lastCompletedPreset: nil,
                    reason: "Backup in progress — Mute Guitar Output is ON."
                ))
            )
            if !postMuteSave.ok {
                // Record error and skip straight into RESTORE_ORIGIN_AND_MUTE cleanup below.
                let errText = "Backup checkpoint save failed: \(postMuteSave.error ?? "write failed")"
                errors.append(BackupErrorEntry(preset: nil, message: errText))
                return await finishBackup(
                    env: env,
                    checker: checker,
                    timing: timing,
                    now: now,
                    onState: onState,
                    onProgress: onProgress,
                    backupId: backupId,
                    startedAt: startedAt,
                    appVersion: appVersion,
                    firmware: firmware,
                    originPreset: originPreset,
                    originIsEmpty: plan.originIsEmpty,
                    effectiveOriginalMute: effectiveOriginalMute,
                    muteConfirmed: muteConfirmed,
                    muteWasForcedOn: muteWasForcedOn,
                    wroteRecoveryMarker: wroteRecoveryMarker,
                    switchedAny: false,
                    cancelled: false,
                    disconnected: false,
                    muteLostDuringScan: false,
                    dirtyDuringScan: false,
                    preSwitchAbortCode: nil,
                    preSwitchAbortError: nil,
                    interruptReason: "",
                    storageFailureError: errText,
                    lastCompletedPreset: nil,
                    lastConfirmedPreset: nil,
                    done: 0,
                    totalUsed: totalUsed,
                    pedalData: pedalData,
                    entriesByNumber: entriesByNumber,
                    bypassedUnreadSlots: bypassedUnreadSlots,
                    errors: errors,
                    safeSave: safeSave,
                    buildManifest: buildManifest
                )
            }
        }

        // 5. SCAN_PRESETS (non-empty presets only; origin first if non-empty)
        await onState(.scanPresets)
        await onProgress(BackupProgress(
            phase: .scanPresets,
            done: 0,
            total: totalUsed,
            message: totalUsed == 0 ? "No non-empty presets to scan." : "Starting preset scan…",
            muteStatus: "Mute Guitar Output: ON (confirmed)"
        ))

        var switchedAny = false
        var cancelled = false
        var disconnected = false
        var muteLostDuringScan = false
        var dirtyDuringScan = false
        var preSwitchAbortCode: String? = nil
        var preSwitchAbortError: String? = nil
        var interruptReason = ""
        var storageFailureError = ""
        var lastCompletedPreset: Int? = nil
        var lastConfirmedPreset: Int? = nil
        var done = 0

        for n in plan.scanOrder {
            if isCancelRequested() {
                cancelled = true
                break
            }
            if !(await env.isStillConnected()) {
                disconnected = true
                interruptReason = "Pedal disconnected during backup."
                break
            }
            if !(await env.isListStillValid(token: listToken)) {
                disconnected = true
                interruptReason = "The preset list changed on the pedal during backup."
                break
            }
            // P0 (1): Never continue switching presets if Mute Guitar Output left confirmed ON!
            if !(await env.isMuteConfirmedOn()) {
                muteLostDuringScan = true
                interruptReason = "Mute Guitar Output left confirmed ON during backup; stopped switching presets immediately."
                errors.append(BackupErrorEntry(preset: n, message: interruptReason))
                break
            }
            // Round-2 P0 (1): Never continue switching presets if unsaved edits appeared on the pedal!
            if await env.isDirty() {
                dirtyDuringScan = true
                interruptReason = "Unsaved edits appeared on the pedal during backup; stopped switching presets immediately."
                errors.append(BackupErrorEntry(preset: n, message: interruptReason))
                break
            }

            let presetLabel = listRes.presetNames[n].flatMap { $0.isEmpty ? nil : $0 } ?? "Preset \(n)"
            await onProgress(BackupProgress(
                phase: .scanPresets,
                done: done,
                total: totalUsed,
                currentPreset: n,
                presetName: presetLabel,
                message: "Backing up preset \(done + 1) of \(totalUsed) (#\(n) \(presetLabel))…",
                muteStatus: "Mute Guitar Output: ON (confirmed)"
            ))

            let current = await env.currentPresetNumber()
            let readRes: BackupPresetReadResult
            if current != n {
                // Round-3 P1 (2): Check cancellation before preSwitchSafetyCheck AND again immediately after it
                // so a cancel arriving while the state request is in flight can NEVER send a first preset switch!
                if isCancelRequested() {
                    cancelled = true
                    break
                }
                // P0 (3): Immediately before the VERY FIRST preset switch, freshly re-verify !dirty & pinned originPreset!
                if !switchedAny {
                    let guardRes = await env.preSwitchSafetyCheck(expectedOrigin: originPreset, timeout: timing.presetTimeoutSeconds)
                    if !(await env.isStillConnected()) {
                        disconnected = true
                        interruptReason = "Pedal disconnected before switching to preset \(n)."
                        break
                    }
                    if !guardRes.ok {
                        preSwitchAbortCode = guardRes.code ?? "pre_switch_aborted"
                        preSwitchAbortError = guardRes.error ?? "Pedal state changed before switching presets; nothing was switched."
                        errors.append(BackupErrorEntry(preset: originPreset, message: preSwitchAbortError!))
                        break
                    }
                    if isCancelRequested() {
                        cancelled = true
                        break
                    }
                    // Re-check mute & dirty right after preSwitchSafetyCheck await before sending type-29!
                    if !(await env.isMuteConfirmedOn()) {
                        muteLostDuringScan = true
                        interruptReason = "Mute Guitar Output left confirmed ON before switching presets; aborted."
                        errors.append(BackupErrorEntry(preset: n, message: interruptReason))
                        break
                    }
                    if await env.isDirty() {
                        dirtyDuringScan = true
                        interruptReason = "Unsaved edits appeared on the pedal before switching presets; aborted."
                        errors.append(BackupErrorEntry(preset: n, message: interruptReason))
                        break
                    }
                }
                if isCancelRequested() {
                    cancelled = true
                    break
                }
                switchedAny = true
                readRes = await env.loadAndSettlePreset(n, timeout: timing.presetTimeoutSeconds, retries: 1, originRestore: false)
                if readRes.ok { lastConfirmedPreset = n }
            } else {
                readRes = await env.settleCurrentPreset(n, timeout: timing.presetTimeoutSeconds, retries: 1)
                if readRes.ok { lastConfirmedPreset = n }
            }

            if !(await env.isStillConnected()) {
                disconnected = true
                interruptReason = "Pedal disconnected while reading preset \(n)."
                break
            }
            if !(await env.isListStillValid(token: listToken)) {
                disconnected = true
                interruptReason = "The preset list changed while reading preset \(n)."
                break
            }
            if !(await env.isMuteConfirmedOn()) {
                muteLostDuringScan = true
                interruptReason = "Mute Guitar Output left confirmed ON while reading preset \(n); stopped switching presets immediately."
                errors.append(BackupErrorEntry(preset: n, message: interruptReason))
                break
            }
            let dirtyAfterRead = await env.isDirty()
            if readRes.unsavedEdits || dirtyAfterRead {
                dirtyDuringScan = true
                interruptReason = readRes.unsavedEdits ? readRes.error ?? "" : "Unsaved edits appeared on the pedal while reading preset \(n); stopped switching presets immediately."
                errors.append(BackupErrorEntry(preset: n, message: interruptReason))
                break
            }

            if !readRes.ok {
                let errText = readRes.error ?? "Preset \(n) did not respond in time."
                entriesByNumber[n] = BackupPresetEntry(number: n, status: .failed, preset: nil)
                errors.append(BackupErrorEntry(preset: n, message: errText))
            } else {
                let ser = await env.serializeCurrentPreset(n)
                if !ser.ok || ser.presetJSON == nil {
                    let errText = ser.error ?? "Could not serialize preset \(n)."
                    entriesByNumber[n] = BackupPresetEntry(number: n, status: .failed, preset: nil)
                    errors.append(BackupErrorEntry(preset: n, message: errText))
                } else {
                    let pJSON = ser.presetJSON!
                    entriesByNumber[n] = BackupPresetEntry(number: n, status: ser.status, preset: pJSON)
                    if !ser.bypassedUnreadSlots.isEmpty {
                        bypassedUnreadSlots.append(BackupBypassedUnreadEntry(preset: n, slots: ser.bypassedUnreadSlots))
                    }
                    if let mic = ser.cabSlotMic, pedalData.cabSlotMics[mic.slot] == nil {
                        pedalData.cabSlotMics[mic.slot] = mic.info
                    }
                }
            }

            lastCompletedPreset = n
            done += 1
            await onProgress(BackupProgress(
                phase: .scanPresets,
                done: done,
                total: totalUsed,
                currentPreset: n,
                presetName: presetLabel,
                message: "Backed up \(done) of \(totalUsed) presets…",
                muteStatus: "Mute Guitar Output: ON (confirmed)"
            ))

            if done < totalUsed && done % timing.checkpointEvery == 0 {
                let partialDoc = BackupPlan.buildDocument(
                    appVersion: appVersion,
                    firmware: firmware,
                    exportedAt: startedDate,
                    pedal: pedalData,
                    entries: entriesByNumber
                )
                let checkedPartial = checker.check(partialDoc.data)
                if checkedPartial.ok {
                    let markerUpdate: BackupMarkerUpdate = muteWasForcedOn ? .set(BackupInterruptedMarker(
                        backupId: backupId,
                        state: .inProgress,
                        startedAt: startedAt,
                        updatedAt: BackupManifestValidator.formatISO8601(now()),
                        originPreset: originPreset,
                        originalMuteOutput: effectiveOriginalMute,
                        muteConfirmed: muteConfirmed,
                        muteWasForcedOn: muteWasForcedOn,
                        muteRestored: false,
                        lastCompletedPreset: lastCompletedPreset,
                        reason: "Backup in progress (\(done) of \(totalUsed) presets)."
                    )) : .unchanged
                    let cpRes = await safeSave(
                        backupId: backupId,
                        backupData: partialDoc.data,
                        manifest: buildManifest(
                            backupId: backupId,
                            originalMute: effectiveOriginalMute,
                            muteConfirmed: muteConfirmed,
                            muteWasForcedOn: muteWasForcedOn,
                            lastCompletedPreset: lastCompletedPreset
                        ),
                        marker: markerUpdate
                    )
                    if !cpRes.ok {
                        storageFailureError = "Backup checkpoint save failed: \(cpRes.error ?? "write failed")"
                        errors.append(BackupErrorEntry(preset: n, message: storageFailureError))
                        // Break out to RESTORE_ORIGIN_AND_MUTE so the pedal is ALWAYS restored/unmuted!
                        break
                    }
                }
            }
        }

        // 6. RESTORE_ORIGIN_AND_MUTE + 7. FINALIZE
        return await finishBackup(
            env: env,
            checker: checker,
            timing: timing,
            now: now,
            onState: onState,
            onProgress: onProgress,
            backupId: backupId,
            startedAt: startedAt,
            appVersion: appVersion,
            firmware: firmware,
            originPreset: originPreset,
            originIsEmpty: plan.originIsEmpty,
            effectiveOriginalMute: effectiveOriginalMute,
            muteConfirmed: muteConfirmed,
            muteWasForcedOn: muteWasForcedOn,
            wroteRecoveryMarker: wroteRecoveryMarker,
            switchedAny: switchedAny,
            cancelled: cancelled,
            disconnected: disconnected,
            muteLostDuringScan: muteLostDuringScan,
            dirtyDuringScan: dirtyDuringScan,
            preSwitchAbortCode: preSwitchAbortCode,
            preSwitchAbortError: preSwitchAbortError,
            interruptReason: interruptReason,
            storageFailureError: storageFailureError,
            lastCompletedPreset: lastCompletedPreset,
            lastConfirmedPreset: lastConfirmedPreset,
            done: done,
            totalUsed: totalUsed,
            pedalData: pedalData,
            entriesByNumber: entriesByNumber,
            bypassedUnreadSlots: bypassedUnreadSlots,
            errors: errors,
            safeSave: safeSave,
            buildManifest: buildManifest
        )
    }

    // MARK: - Step 6 (RESTORE_ORIGIN_AND_MUTE) & Step 7 (FINALIZE)

    private static func finishBackup(
        env: any BackupEnvironment,
        checker: NanoPresetChecker,
        timing: BackupTiming,
        now: @Sendable () -> Date,
        onState: @Sendable (BackupPhase) async -> Void,
        onProgress: @Sendable (BackupProgress) async -> Void,
        backupId: String,
        startedAt: String,
        appVersion: String?,
        firmware: String?,
        originPreset: Int,
        originIsEmpty: Bool,
        effectiveOriginalMute: Bool,
        muteConfirmed: Bool,
        muteWasForcedOn: Bool,
        wroteRecoveryMarker: Bool,
        switchedAny: Bool,
        cancelled: Bool,
        disconnected initialDisconnected: Bool,
        muteLostDuringScan initialMuteLostDuringScan: Bool,
        dirtyDuringScan initialDirtyDuringScan: Bool,
        preSwitchAbortCode: String?,
        preSwitchAbortError: String?,
        interruptReason initialInterruptReason: String,
        storageFailureError: String,
        lastCompletedPreset: Int?,
        lastConfirmedPreset: Int?,
        done: Int,
        totalUsed: Int,
        pedalData: BackupPedalData,
        entriesByNumber: [Int: BackupPresetEntry],
        bypassedUnreadSlots: [BackupBypassedUnreadEntry],
        errors initialErrors: [BackupErrorEntry],
        safeSave: (String, Data?, BackupManifest?, BackupMarkerUpdate) async -> BackupStorageSaveResult,
        buildManifest: (String, BackupManifestState, Bool, Bool, Bool, String?, Bool, Bool?, Bool, Bool, Bool, Int?) -> BackupManifest
    ) async -> BackupRunResult {
        var disconnected = initialDisconnected
        var muteLostDuringScan = initialMuteLostDuringScan
        var dirtyDuringScan = initialDirtyDuringScan
        var interruptReason = initialInterruptReason
        var errors = initialErrors

        await onState(.restoreOriginAndMute)
        var originRestored = true
        var originSkippedEmpty = false
        var emptyOriginSafeToUnmute = false
        var originNote: String? = nil
        var originRestoreWarning: String? = nil
        var muteRestored = !muteWasForcedOn
        var muteRestoreWarning: String? = nil
        var unmuteExpectedPreset: Int? = nil
        var allowDirtyForUnmute = false
        let stateUnconfirmedOrChanged = (preSwitchAbortCode == "origin_changed" || preSwitchAbortCode == "state_unconfirmed")

        let stillConnectedAtCleanup = await env.isStillConnected()
        if !disconnected && stillConnectedAtCleanup {
            // Round-2 P0 (2): Re-check live mute and dirty status BEFORE deciding whether cleanup may switch presets!
            let currentAfter = await env.currentPresetNumber()
            let liveMuteOn = await env.isMuteConfirmedOn()
            let liveDirty = await env.isDirty()
            if !liveMuteOn {
                muteLostDuringScan = true
                if interruptReason.isEmpty {
                    interruptReason = "Mute Guitar Output left confirmed ON before cleanup; skipped preset restore."
                    errors.append(BackupErrorEntry(preset: nil, message: interruptReason))
                }
            }
            if liveDirty && preSwitchAbortCode == nil {
                dirtyDuringScan = true
                if interruptReason.isEmpty {
                    interruptReason = "Unsaved edits appeared on the pedal before cleanup; skipped preset restore."
                    errors.append(BackupErrorEntry(preset: nil, message: interruptReason))
                }
            }

            if stateUnconfirmedOrChanged {
                // Round-3 P0 (1): ALWAYS fail closed on changed or unconfirmed state — INCLUDING empty-origin backups!
                // Never switch presets and NEVER send a Mute OFF write; retain the recovery marker!
                originSkippedEmpty = originIsEmpty
                originRestored = false
                originRestoreWarning = preSwitchAbortError
                    ?? "Could not confirm the active preset on the pedal; left the pedal untouched and kept Mute Guitar Output ON for safety."
            } else if originIsEmpty {
                // Never reload an empty origin preset (authoritative emptyPresetEntry may have hidden leftovers in flash).
                originSkippedEmpty = true
                originNote = "Origin Preset \(originPreset) is empty, so it was not reloaded after the backup."
                if !switchedAny {
                    // Round-3 P0 (1): Even for empty origin, fail closed if hardware moved away from originPreset!
                    if muteLostDuringScan {
                        originRestored = false
                        originRestoreWarning = interruptReason
                    } else if currentAfter == originPreset {
                        originRestored = true
                        unmuteExpectedPreset = originPreset
                        allowDirtyForUnmute = (preSwitchAbortCode == "dirty" || dirtyDuringScan)
                    } else {
                        originRestored = false
                        let currentDesc = currentAfter > 0 ? "now Preset \(currentAfter)" : "preset change in progress"
                        originRestoreWarning = "The active preset changed on the pedal (\(currentDesc), originally empty Preset \(originPreset)); left the pedal untouched and kept Mute Guitar Output ON for safety."
                        errors.append(BackupErrorEntry(preset: originPreset, message: originRestoreWarning!))
                    }
                } else {
                    originRestored = false
                    if muteLostDuringScan || dirtyDuringScan || liveDirty || lastConfirmedPreset == nil {
                        emptyOriginSafeToUnmute = false
                        originRestoreWarning = originRestoreWarning ?? (interruptReason.isEmpty
                            ? "Could not confirm safe pedal state after empty-origin backup; kept Mute Guitar Output ON for safety."
                            : interruptReason)
                    } else {
                        emptyOriginSafeToUnmute = true
                        unmuteExpectedPreset = lastConfirmedPreset
                        allowDirtyForUnmute = false
                    }
                }
            } else if !switchedAny {
                // Round-2 P0 (2): Backup NEVER sent a type-29 switch (`switchedAny == false`), so cleanup MUST NEVER
                // send a preset switch (even if cancel + hardware footswitch moved the pedal to another preset!).
                if muteLostDuringScan {
                    originRestored = (currentAfter == originPreset)
                    if !originRestored { originRestoreWarning = interruptReason }
                } else if currentAfter == originPreset {
                    // Pedal appears untouched on the user's origin preset — still freshly revalidated before any Mute OFF write!
                    originRestored = true
                    unmuteExpectedPreset = originPreset
                    allowDirtyForUnmute = (preSwitchAbortCode == "dirty" || dirtyDuringScan)
                } else {
                    // Hardware switched presets while switchedAny == false: leave pedal untouched and NEVER unmute blindly!
                    originRestored = false
                    let currentDesc = currentAfter > 0 ? "now Preset \(currentAfter)" : "preset change in progress"
                    originRestoreWarning = "The active preset changed on the pedal (\(currentDesc), originally Preset \(originPreset)); left the pedal untouched and kept Mute Guitar Output ON for safety."
                    errors.append(BackupErrorEntry(preset: originPreset, message: originRestoreWarning!))
                }
            } else if muteLostDuringScan {
                // P0 (1) & Round-2 P0 (2): Never send a cleanup type-29 switch when Mute is NOT confirmed ON!
                originRestored = false
                originRestoreWarning = interruptReason
            } else if dirtyDuringScan || liveDirty {
                // Round-2 P0 (2): Never send a cleanup type-29 switch over unsaved edits, and NEVER unmute blindly!
                originRestored = false
                originRestoreWarning = "Unsaved edits appeared on the pedal during backup; left Preset \(currentAfter) untouched instead of switching back to Preset \(originPreset), and kept Mute Guitar Output ON for safety."
                errors.append(BackupErrorEntry(preset: originPreset, message: originRestoreWarning!))
            } else {
                // switchedAny == true && liveMuteOn == true && !dirtyDuringScan && !liveDirty:
                // P0 (2): Always send type-29 and require a FRESH confirmed state dump on originPreset before unmuting!
                // Round-3 P1 (2): If already cancelled, do not retry origin restore (`retries: 0`); live cancellation
                // during attempt 0 also blocks retry inside `loadAndSettlePreset`.
                await onProgress(BackupProgress(
                    phase: .restoreOriginAndMute,
                    done: done,
                    total: totalUsed,
                    currentPreset: originPreset,
                    message: "Returning to preset \(originPreset)…",
                    muteStatus: effectiveOriginalMute ? "Mute Guitar Output: keeping ON" : "Mute Guitar Output: ON (returning to origin)"
                ))
                let backRes = await env.loadAndSettlePreset(
                    originPreset,
                    timeout: timing.presetTimeoutSeconds,
                    retries: cancelled ? 0 : 1,
                    originRestore: true
                )
                let stillConnAfterBack = await env.isStillConnected()
                let muteStillOnAfterBack = await env.isMuteConfirmedOn()
                let dirtyNow = await env.isDirty(), dirtyAfterBack = backRes.unsavedEdits || dirtyNow
                originRestored = backRes.ok && stillConnAfterBack && muteStillOnAfterBack && !dirtyAfterBack
                if originRestored {
                    unmuteExpectedPreset = originPreset
                    allowDirtyForUnmute = false
                }
                if !stillConnAfterBack {
                    disconnected = true
                    interruptReason = "Pedal disconnected while returning to preset \(originPreset)."
                } else if !muteStillOnAfterBack {
                    muteLostDuringScan = true
                    originRestoreWarning = "Mute Guitar Output left confirmed ON while returning to origin Preset \(originPreset)."
                    errors.append(BackupErrorEntry(preset: originPreset, message: originRestoreWarning!))
                } else if dirtyAfterBack {
                    dirtyDuringScan = true
                    originRestoreWarning = "Unsaved edits appeared while returning to origin Preset \(originPreset); Mute Guitar Output was kept ON for safety." + (backRes.unsavedEdits ? backRes.error.map { " " + $0 } ?? "" : "")
                    errors.append(BackupErrorEntry(preset: originPreset, message: originRestoreWarning!))
                } else if !originRestored {
                    originRestoreWarning = "Could not return to origin Preset \(originPreset); Mute Guitar Output was kept ON for safety. Switch back to your preset and check Mute before playing." + (backRes.refused ? backRes.error.map { " " + $0 } ?? "" : "")
                    errors.append(BackupErrorEntry(preset: originPreset, message: originRestoreWarning!))
                }
            }

            let stillConnectedForMute = await env.isStillConnected()
            if !disconnected && stillConnectedForMute && muteWasForcedOn {
                let safeToUnmute = !muteLostDuringScan
                    && !stateUnconfirmedOrChanged
                    && (originRestored || emptyOriginSafeToUnmute)
                if !safeToUnmute {
                    // Fail closed: DO NOT send any Mute OFF write onto a changed, unconfirmed, or dirty preset!
                    muteRestored = false
                    muteRestoreWarning = originRestoreWarning ?? (interruptReason.isEmpty ? nil : interruptReason)
                } else {
                    await onProgress(BackupProgress(
                        phase: .restoreOriginAndMute,
                        done: done,
                        total: totalUsed,
                        currentPreset: originPreset,
                        message: "Restoring Mute Guitar Output…",
                        muteStatus: "Mute Guitar Output: restoring OFF…"
                    ))
                    let unmuteRes = await env.setAndConfirmMuteOutput(
                        false,
                        timeout: timing.muteTimeoutSeconds,
                        retries: 1,
                        expectedPresetForUnmute: unmuteExpectedPreset,
                        allowDirtyForUnmute: allowDirtyForUnmute
                    )
                    if unmuteRes.confirmed && BackupPlan.isFreshExactMute(unmuteRes, wantOn: false) {
                        muteRestored = true
                    } else {
                        muteRestored = false
                        muteRestoreWarning = unmuteRes.error
                            ?? "Backup finished, but Mute Guitar Output could not be confirmed OFF (type 66 field 16 === 0). Check or restore Mute before playing."
                        errors.append(BackupErrorEntry(preset: nil, message: muteRestoreWarning!))
                    }
                }
            }
        } else {
            originRestored = false
            if muteWasForcedOn { muteRestored = false }
        }

        // 7. FINALIZE & VALIDATE against format/backup.schema.json
        let finishedDate = now()
        let finishedAt = BackupManifestValidator.formatISO8601(finishedDate)
        let backupDoc = BackupPlan.buildDocument(
            appVersion: appVersion,
            firmware: firmware,
            exportedAt: finishedDate,
            pedal: pedalData,
            entries: entriesByNumber
        )
        let checkRes = checker.check(backupDoc.data)
        let needRecoveryBanner = disconnected || muteLostDuringScan || (muteWasForcedOn && !muteRestored)
        let originFailed = !originRestored && !originSkippedEmpty && !disconnected && !muteLostDuringScan
        let preSwitchAborted = preSwitchAbortCode != nil
        let counts = BackupPlan.countStatuses(entriesByNumber)

        func makeMarker(reason: String) -> BackupInterruptedMarker? {
            guard needRecoveryBanner else { return nil }
            return BackupInterruptedMarker(
                backupId: backupId,
                state: (disconnected || muteLostDuringScan) ? .interrupted : .muteUnrestored,
                startedAt: startedAt,
                updatedAt: finishedAt,
                originPreset: originPreset,
                originSkippedEmpty: originSkippedEmpty,
                originalMuteOutput: effectiveOriginalMute,
                muteConfirmed: muteConfirmed,
                muteWasForcedOn: muteWasForcedOn,
                muteRestored: muteRestored,
                lastCompletedPreset: lastCompletedPreset,
                reason: reason
            )
        }
        // P1 (5): Only clear the recovery marker if THIS run wrote it; otherwise leave any existing marker untouched.
        func markerUpdateFor(_ marker: BackupInterruptedMarker?) -> BackupMarkerUpdate {
            if let marker { return .set(marker) }
            return wroteRecoveryMarker ? .clear : .unchanged
        }

        if !checkRes.ok {
            let schemaErr = "Backup schema validation failed: " + checkRes.errors.map {
                ($0.path.isEmpty ? "" : "\($0.path): ") + $0.message
            }.joined(separator: " ")
            errors.append(BackupErrorEntry(preset: nil, message: schemaErr))
            let marker = makeMarker(reason: (!interruptReason.isEmpty ? interruptReason : nil) ?? originRestoreWarning ?? muteRestoreWarning ?? schemaErr)
            let failedManifest = BackupManifest(
                backupId: backupId,
                state: .failed,
                inProgress: false,
                interrupted: disconnected || muteLostDuringScan || cancelled || originFailed,
                incomplete: true,
                startedAt: startedAt,
                finishedAt: finishedAt,
                originPreset: originPreset,
                originSkippedEmpty: originSkippedEmpty,
                originalMuteOutput: effectiveOriginalMute,
                muteConfirmed: muteConfirmed,
                muteWasForcedOn: muteWasForcedOn,
                muteRestored: muteRestored,
                relinkedWarningShown: true,
                recoveryDismissed: false,
                lastCompletedPreset: lastCompletedPreset,
                counts: counts,
                bypassedUnreadSlots: bypassedUnreadSlots,
                errors: errors,
                backupSha256: nil,
                appVersion: appVersion,
                firmware: firmware
            )
            _ = await safeSave(backupId, nil, failedManifest, markerUpdateFor(marker))
            await onState(.failed)
            return BackupRunResult(
                ok: false,
                phase: .failed,
                code: "schema_invalid",
                error: schemaErr,
                backupId: backupId,
                complete: false,
                manifest: failedManifest,
                counts: counts,
                bypassedUnreadSlots: bypassedUnreadSlots,
                errors: errors,
                originPreset: originPreset,
                originRestored: originRestored,
                originSkippedEmpty: originSkippedEmpty,
                originNote: originNote,
                originRestoreWarning: originRestoreWarning,
                originalMuteOutput: effectiveOriginalMute,
                muteConfirmed: muteConfirmed,
                muteWasForcedOn: muteWasForcedOn,
                muteRestored: muteRestored,
                muteRestoreWarning: muteRestoreWarning,
                interruptedMarker: marker,
                switchedAny: switchedAny
            )
        }

        let finalPhase: BackupPhase
        let manifestState: BackupManifestState
        if disconnected || muteLostDuringScan || dirtyDuringScan {
            finalPhase = .interrupted; manifestState = .interrupted
        } else if preSwitchAborted || !storageFailureError.isEmpty {
            finalPhase = .failed; manifestState = .failed
        } else if cancelled {
            finalPhase = .cancelled; manifestState = .cancelled
        } else if originFailed || (muteWasForcedOn && !muteRestored) {
            finalPhase = .partial; manifestState = .partial
        } else if backupDoc.complete {
            finalPhase = .done; manifestState = .complete
        } else {
            finalPhase = .partial; manifestState = .partial
        }

        let marker = makeMarker(reason: (!interruptReason.isEmpty ? interruptReason : nil) ?? originRestoreWarning ?? muteRestoreWarning ?? "Backup was interrupted.")
        let finalManifest = BackupManifest(
            backupId: backupId,
            state: manifestState,
            inProgress: false,
            interrupted: disconnected || muteLostDuringScan || dirtyDuringScan || cancelled || originFailed || !storageFailureError.isEmpty,
            incomplete: !backupDoc.complete || !storageFailureError.isEmpty || preSwitchAborted || muteLostDuringScan || dirtyDuringScan,
            startedAt: startedAt,
            finishedAt: finishedAt,
            originPreset: originPreset,
            originSkippedEmpty: originSkippedEmpty,
            originalMuteOutput: effectiveOriginalMute,
            muteConfirmed: muteConfirmed,
            muteWasForcedOn: muteWasForcedOn,
            muteRestored: muteRestored,
            relinkedWarningShown: true,
            recoveryDismissed: false,
            lastCompletedPreset: lastCompletedPreset,
            counts: counts,
            bypassedUnreadSlots: bypassedUnreadSlots,
            errors: errors,
            backupSha256: nil,
            appVersion: appVersion,
            firmware: firmware
        )

        let saved = await safeSave(backupId, backupDoc.data, finalManifest, markerUpdateFor(marker))
        if !saved.ok {
            let saveErr = !storageFailureError.isEmpty
                ? "\(storageFailureError) (Final save also failed: \(saved.error ?? "write failed"))"
                : (saved.error ?? "Final backup save failed.")
            errors.append(BackupErrorEntry(preset: nil, message: saved.error ?? "write failed"))
            await onState(.failed)
            return BackupRunResult(
                ok: false,
                phase: .failed,
                code: "storage_write_failed",
                error: saveErr,
                backupId: backupId,
                complete: false,
                counts: counts,
                bypassedUnreadSlots: bypassedUnreadSlots,
                errors: errors,
                originPreset: originPreset,
                originRestored: originRestored,
                originSkippedEmpty: originSkippedEmpty,
                originNote: originNote,
                originRestoreWarning: originRestoreWarning,
                originalMuteOutput: effectiveOriginalMute,
                muteConfirmed: muteConfirmed,
                muteWasForcedOn: muteWasForcedOn,
                muteRestored: muteRestored,
                muteRestoreWarning: muteRestoreWarning,
                interruptedMarker: marker,
                switchedAny: switchedAny
            )
        }

        let overallOk = !disconnected && !muteLostDuringScan && !dirtyDuringScan && !preSwitchAborted && !cancelled && storageFailureError.isEmpty && !originFailed && !(muteWasForcedOn && !muteRestored)
        let resultCode: String? = muteLostDuringScan
            ? "mute_lost"
            : dirtyDuringScan
            ? "dirty_during_scan"
            : preSwitchAbortCode
            ?? (!storageFailureError.isEmpty ? "storage_write_failed" : (originFailed ? "origin_restore_failed" : nil))
        let resultError: String? = muteLostDuringScan
            ? interruptReason
            : dirtyDuringScan
            ? (originRestoreWarning ?? interruptReason)
            : preSwitchAbortError
            ?? (!storageFailureError.isEmpty ? storageFailureError : (originFailed ? originRestoreWarning : nil))

        await onState(finalPhase)
        return BackupRunResult(
            ok: overallOk,
            phase: finalPhase,
            code: resultCode,
            error: resultError,
            backupId: backupId,
            complete: backupDoc.complete && !muteLostDuringScan && !dirtyDuringScan && !preSwitchAborted,
            manifest: saved.manifest ?? finalManifest,
            counts: counts,
            bypassedUnreadSlots: bypassedUnreadSlots,
            errors: errors,
            warnings: checkRes.warnings,
            originPreset: originPreset,
            originRestored: originRestored,
            originSkippedEmpty: originSkippedEmpty,
            originNote: originNote,
            originRestoreWarning: originRestoreWarning,
            originalMuteOutput: effectiveOriginalMute,
            muteConfirmed: muteConfirmed,
            muteWasForcedOn: muteWasForcedOn,
            muteRestored: muteRestored,
            muteRestoreWarning: muteRestoreWarning,
            interruptedMarker: marker,
            switchedAny: switchedAny,
            bytes: saved.bytes
        )
    }
}
