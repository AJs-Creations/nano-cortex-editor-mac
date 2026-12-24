// Phase D: Full & Selected-Preset Restore state machine, dry-run diff & missing-asset resolver,
// exact read-back comparator (±0 int/byte/enum, ±1e-4 float32), strict resume-journal validator,
// and plain-text report formatter.
//
// Headless and UI-free inside NanoCore for full Mac / Electron / future-iOS parity.
//
// Mandatory safety invariants enforced here:
//   1. Backup integrity fails closed unless manifestValid && !inProgress && valid 64-hex SHA-256
//      && digestVerified == true && NanoPresetChecker passes with zero errors.
//   2. Pre-flight blocks when disconnected, busy, firstRead/positions unknown, dirty, auditioning,
//      or Mute Guitar Output unreadable (never trusts stale OFF or cached ON).
//   3. originalMuteOutput starts as nil until a fresh type-65 -> type-66 read confirms exact 0 or 1.
//      Mute ON requires exact post-write type-66 field 16 === 1; any later OFF or invalid report
//      immediately invalidates confirmed mute and aborts before the next write or switch.
//   4. Every preset switch, retry, and write dynamically re-checks live confirmed Mute ON + !dirty
//      + !cancelled + !unmuteAborted + connected. Zero type-137 reads for bypassed FX. Any failed
//      apply step aborts the slot WITHOUT calling Save (type 3).
//   5. Resume journal enforces strict boolean parsing (never coerces strings like "false" to true),
//      strict pendingSlots ⊆ targetSlots ⊆ 1...64, persists failed shared slot/footswitch writes
//      across resume, and propagates ALL journal write/clear failures (never reports DONE on error).
//   6. Cleanup switches back to origin ONLY if switchedAny && live Mute ON && !dirty && !cancelled
//      && origin exists & non-empty; requires fresh unanimous origin verification before unmuting;
//      never auto-resumes or auto-unmutes on reconnect.

import Foundation

// MARK: - Constants & Enums

public enum RestorePhase: String, Codable, Equatable, Sendable {
    case idle = "IDLE"
    case precheck = "PRECHECK"
    case muteOutput = "MUTE_OUTPUT"
    case restoreSlots = "RESTORE_SLOTS"
    case restorePresets = "RESTORE_PRESETS"
    case restoreFootswitches = "RESTORE_FOOTSWITCHES"
    case restoreOriginAndMute = "RESTORE_ORIGIN_AND_MUTE"
    case done = "DONE"
    case partial = "PARTIAL"
    case pausedDisconnected = "PAUSED_DISCONNECTED"
    case pausedCancelled = "PAUSED_CANCELLED"
    case failed = "FAILED"
}

public enum RestoreMode: String, Codable, Equatable, Sendable {
    case full
    case selected
}

public enum RestoreJournalStatus: String, Codable, Equatable, Sendable, CaseIterable {
    case inProgress = "in_progress"
    case pausedDisconnected = "paused_disconnected"
    case pausedCancelled = "paused_cancelled"
    case muteUnrestored = "mute_unrestored"
}

public enum RestoreMissingChoice: String, Codable, Equatable, Sendable, CaseIterable {
    case skip
    case keep
    case disable
}

public enum RestoreSlotStatus: String, Codable, Equatable, Sendable, CaseIterable {
    case verified
    case verifiedWithWarnings = "verified_with_warnings"
    case skipped
    case skippedAlreadyEmpty = "skipped_already_empty"
    case mismatch
    case failed
}

public enum RestoreSharedSlotKind: String, Codable, Equatable, Sendable {
    case capture
    case cab
}

public enum RestorePreflightCode: String, Equatable, Sendable {
    case disconnected
    case busy
    case listUnknown = "list_unknown"
    case dirty
    case muteUnreadable = "mute_unreadable"
    case unresolvedRecovery = "unresolved_recovery"
    case journalConflict = "journal_conflict"
}

// MARK: - Journal & Outcome Models (cross-editor compatible with Electron restore-journal.json)

public struct RestoreSlotOutcome: Codable, Equatable, Sendable {
    public var status: RestoreSlotStatus
    public var name: String?
    public var warnings: [String]
    public var diffs: [String]
    public var error: String?
    public var retries: Int

    public init(
        status: RestoreSlotStatus,
        name: String? = nil,
        warnings: [String] = [],
        diffs: [String] = [],
        error: String? = nil,
        retries: Int = 0
    ) {
        self.status = status
        self.name = name
        self.warnings = warnings
        self.diffs = diffs
        self.error = error
        self.retries = max(0, retries)
    }
}

public struct RestoreSlotOutcomeRow: Equatable, Sendable, Identifiable {
    public let number: Int
    public let outcome: RestoreSlotOutcome
    public var id: Int { number }

    public init(number: Int, outcome: RestoreSlotOutcome) {
        self.number = number
        self.outcome = outcome
    }
}

public struct RestoreSharedSlotResult: Codable, Equatable, Sendable, Identifiable {
    public var kind: RestoreSharedSlotKind
    public var slot: Int
    public var name: String
    public var ok: Bool
    public var warning: String?
    public var error: String?

    public var id: String { "\(kind.rawValue)-\(slot)-\(name)" }

    public init(
        kind: RestoreSharedSlotKind,
        slot: Int,
        name: String,
        ok: Bool,
        warning: String? = nil,
        error: String? = nil
    ) {
        self.kind = kind
        self.slot = slot
        self.name = name
        self.ok = ok
        self.warning = warning
        self.error = error
    }
}

public struct RestoreFootswitchResult: Codable, Equatable, Sendable, Identifiable {
    public var label: String
    public var preset: Int
    public var ok: Bool
    public var error: String?

    public var id: String { "\(label)-\(preset)" }

    public init(label: String, preset: Int, ok: Bool, error: String? = nil) {
        self.label = label
        self.preset = preset
        self.ok = ok
        self.error = error
    }
}

public struct RestoreSummaryCounts: Equatable, Sendable {
    public var verified: Int = 0
    public var verifiedWithWarnings: Int = 0
    public var skipped: Int = 0
    public var skippedAlreadyEmpty: Int = 0
    public var mismatch: Int = 0
    public var failed: Int = 0

    public init(
        verified: Int = 0,
        verifiedWithWarnings: Int = 0,
        skipped: Int = 0,
        skippedAlreadyEmpty: Int = 0,
        mismatch: Int = 0,
        failed: Int = 0
    ) {
        self.verified = verified
        self.verifiedWithWarnings = verifiedWithWarnings
        self.skipped = skipped
        self.skippedAlreadyEmpty = skippedAlreadyEmpty
        self.mismatch = mismatch
        self.failed = failed
    }
}

public struct RestoreJournal: Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var backupId: String
    public var runToken: String
    public var backupSha256: String
    public var status: RestoreJournalStatus
    public var mode: RestoreMode
    public var startedAt: String
    public var updatedAt: String
    public var originPreset: Int?
    public var originPresetWasEmpty: Bool
    public var originPresetName: String?
    /// Strictly nil until fresh post-read confirms exact 0 or 1 (never coerced to false).
    public var originalMuteOutput: Bool?
    public var muteConfirmed: Bool
    public var muteWasForcedOn: Bool
    public var muteRestored: Bool
    public var switchedAny: Bool
    public var restoreSlots: Bool
    public var slotsDone: Bool
    public var restoreFootswitches: Bool
    public var footswitchesDone: Bool
    public var applyExpression: Bool
    public var ensureEmptyCleared: Bool
    public var missingCaptureChoices: [String: RestoreMissingChoice]
    public var missingCabChoices: [String: RestoreMissingChoice]
    /// 1-based preset slot numbers (1...64, corresponding to 0...63 pedal indices).
    public var targetSlots: [Int]
    /// Remaining 1-based preset slot numbers (strictly a unique subset of `targetSlots`).
    public var pendingSlots: [Int]
    public var currentSlot: Int?
    public var completedSlots: [String: RestoreSlotOutcome]
    public var expectedPresetNames: [String: String?]
    public var expectedEmptySlots: [Int]
    /// Persisted across resume so failed shared slot / footswitch writes are never lost on resume.
    public var slotResults: [RestoreSharedSlotResult]
    public var footswitchResults: [RestoreFootswitchResult]
    public var reason: String

    public init(
        schemaVersion: Int = RestoreJournal.currentSchemaVersion,
        backupId: String,
        runToken: String,
        backupSha256: String,
        status: RestoreJournalStatus = .inProgress,
        mode: RestoreMode = .full,
        startedAt: String,
        updatedAt: String,
        originPreset: Int? = nil,
        originPresetWasEmpty: Bool = false,
        originPresetName: String? = nil,
        originalMuteOutput: Bool? = nil,
        muteConfirmed: Bool = false,
        muteWasForcedOn: Bool = false,
        muteRestored: Bool = false,
        switchedAny: Bool = false,
        restoreSlots: Bool = false,
        slotsDone: Bool = true,
        restoreFootswitches: Bool = false,
        footswitchesDone: Bool = true,
        applyExpression: Bool = false,
        ensureEmptyCleared: Bool = true,
        missingCaptureChoices: [String: RestoreMissingChoice] = [:],
        missingCabChoices: [String: RestoreMissingChoice] = [:],
        targetSlots: [Int],
        pendingSlots: [Int],
        currentSlot: Int? = nil,
        completedSlots: [String: RestoreSlotOutcome] = [:],
        expectedPresetNames: [String: String?] = [:],
        expectedEmptySlots: [Int] = [],
        slotResults: [RestoreSharedSlotResult] = [],
        footswitchResults: [RestoreFootswitchResult] = [],
        reason: String = ""
    ) {
        self.schemaVersion = schemaVersion
        self.backupId = backupId
        self.runToken = runToken
        self.backupSha256 = backupSha256
        self.status = status
        self.mode = mode
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.originPreset = originPreset
        self.originPresetWasEmpty = originPresetWasEmpty
        self.originPresetName = originPresetName
        self.originalMuteOutput = originalMuteOutput
        self.muteConfirmed = muteConfirmed
        self.muteWasForcedOn = muteWasForcedOn
        self.muteRestored = muteRestored
        self.switchedAny = switchedAny
        self.restoreSlots = restoreSlots
        self.slotsDone = slotsDone
        self.restoreFootswitches = restoreFootswitches
        self.footswitchesDone = footswitchesDone
        self.applyExpression = applyExpression
        self.ensureEmptyCleared = ensureEmptyCleared
        self.missingCaptureChoices = missingCaptureChoices
        self.missingCabChoices = missingCabChoices
        self.targetSlots = targetSlots
        self.pendingSlots = pendingSlots
        self.currentSlot = currentSlot
        self.completedSlots = completedSlots
        self.expectedPresetNames = expectedPresetNames
        self.expectedEmptySlots = expectedEmptySlots
        self.slotResults = slotResults
        self.footswitchResults = footswitchResults
        self.reason = reason
    }
}

// MARK: - Strict Restore Journal Validator & Serializer

public struct RestoreJournalValidationError: Error, Equatable, Sendable, LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum RestoreJournalValidator {
    private static let boolFieldNames: [String] = [
        "originPresetWasEmpty",
        "muteConfirmed",
        "muteWasForcedOn",
        "muteRestored",
        "switchedAny",
        "restoreSlots",
        "slotsDone",
        "restoreFootswitches",
        "footswitchesDone",
        "applyExpression",
        "ensureEmptyCleared",
    ]

    public static func isValidRunToken(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count >= 14, bytes.count <= 66, bytes[0] == 0x72, bytes[1] == 0x5F else { return false } // "r_"
        return bytes[2...].allSatisfy { b in
            (0x30...0x39).contains(b) || (0x61...0x66).contains(b)
        }
    }

    public static func generateRunToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 12)
        for i in bytes.indices {
            bytes[i] = UInt8.random(in: 0...255)
        }
        return "r_" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Strict JSON parser using `JSONValue`:
    /// - Rejects non-boolean values (e.g., `"false"`, `0`, `1`) for EVERY boolean flag!
    /// - Rejects non-null/non-boolean `originalMuteOutput`!
    /// - Enforces `targetSlots` unique non-empty within `1...64` (0...63 pedal index).
    /// - Enforces `pendingSlots` unique and strictly a subset of `targetSlots`.
    /// - Enforces `currentSlot` nil or inside `targetSlots`.
    /// - Enforces valid `backupId`, `runToken`, `backupSha256`, `status`, `mode`, `schemaVersion == 1`.
    public static func parseStrict(
        from data: Data,
        expectedBackupId: String
    ) -> Result<RestoreJournal, RestoreJournalValidationError> {
        guard let root = try? JSONValue.parse(data), case .object(let obj) = root else {
            return .failure(RestoreJournalValidationError("Restore journal is not valid UTF-8 JSON."))
        }
        return parseStrict(from: obj, expectedBackupId: expectedBackupId)
    }

    public static func parseStrict(
        from obj: [String: JSONValue],
        expectedBackupId: String
    ) -> Result<RestoreJournal, RestoreJournalValidationError> {
        guard let schema = strictInt(obj["schemaVersion"]), schema == RestoreJournal.currentSchemaVersion else {
            return .failure(RestoreJournalValidationError("Restore journal has unsupported schemaVersion."))
        }
        guard case .string(let bkId)? = obj["backupId"], bkId == expectedBackupId,
              BackupManifestValidator.isValidBackupID(bkId) else {
            return .failure(RestoreJournalValidationError("Restore journal backupId does not match folder."))
        }
        guard case .string(let runToken)? = obj["runToken"], isValidRunToken(runToken) else {
            return .failure(RestoreJournalValidationError("Restore journal has invalid runToken."))
        }
        guard case .string(let sha)? = obj["backupSha256"], BackupManifestValidator.isValidSHA256(sha) else {
            return .failure(RestoreJournalValidationError("Restore journal has invalid backupSha256."))
        }
        guard case .string(let statusStr)? = obj["status"],
              let status = RestoreJournalStatus(rawValue: statusStr) else {
            return .failure(RestoreJournalValidationError("Restore journal has invalid status."))
        }
        guard case .string(let modeStr)? = obj["mode"],
              let mode = RestoreMode(rawValue: modeStr) else {
            return .failure(RestoreJournalValidationError("Restore journal has invalid mode."))
        }

        // originalMuteOutput MUST strictly be null or Bool (never coerced from string/int!)
        let originalMuteOutput: Bool?
        guard let muteVal = obj["originalMuteOutput"] else {
            return .failure(RestoreJournalValidationError("Restore journal is missing originalMuteOutput."))
        }
        switch muteVal {
        case .null:
            originalMuteOutput = nil
        case .bool(let b):
            originalMuteOutput = b
        default:
            return .failure(RestoreJournalValidationError("Restore journal originalMuteOutput must be boolean or null."))
        }

        // Strict boolean check for EVERY boolean field — reject string "false", numbers, etc.!
        for key in boolFieldNames {
            if let v = obj[key] {
                guard case .bool = v else {
                    return .failure(RestoreJournalValidationError("Restore journal field “\(key)” must be a strict boolean."))
                }
            }
        }
        func boolVal(_ key: String, default fallback: Bool) -> Bool {
            if case .bool(let b)? = obj[key] { return b }
            return fallback
        }

        // Validate targetSlots (1...64, non-empty, unique)
        guard case .array(let rawTargets)? = obj["targetSlots"],
              !rawTargets.isEmpty, rawTargets.count <= 64 else {
            return .failure(RestoreJournalValidationError("Restore journal targetSlots must contain 1 to 64 slots."))
        }
        var targetSlots: [Int] = []
        var targetSet = Set<Int>()
        for v in rawTargets {
            guard let n = strictInt(v), (1...64).contains(n), targetSet.insert(n).inserted else {
                return .failure(RestoreJournalValidationError("Restore journal targetSlots contains invalid or duplicate slot numbers."))
            }
            targetSlots.append(n)
        }

        // Validate pendingSlots (strictly unique subset of targetSlots, 0...64)
        guard case .array(let rawPending)? = obj["pendingSlots"], rawPending.count <= 64 else {
            return .failure(RestoreJournalValidationError("Restore journal pendingSlots must be an array."))
        }
        var pendingSlots: [Int] = []
        var pendingSet = Set<Int>()
        for v in rawPending {
            guard let n = strictInt(v), (1...64).contains(n), targetSet.contains(n), pendingSet.insert(n).inserted else {
                return .failure(RestoreJournalValidationError("Restore journal pendingSlots contains a slot outside targetSlots or duplicate."))
            }
            pendingSlots.append(n)
        }

        // Validate currentSlot (nil or inside targetSlots)
        let currentSlot: Int?
        if let curVal = obj["currentSlot"], curVal != .null {
            guard let n = strictInt(curVal), (1...64).contains(n), targetSet.contains(n) else {
                return .failure(RestoreJournalValidationError("Restore journal currentSlot is outside targetSlots."))
            }
            currentSlot = n
        } else {
            currentSlot = nil
        }

        let originPreset: Int?
        if let oVal = obj["originPreset"], oVal != .null {
            guard let n = strictInt(oVal), (1...64).contains(n) else {
                return .failure(RestoreJournalValidationError("Restore journal originPreset is out of range 1...64."))
            }
            originPreset = n
        } else {
            originPreset = nil
        }

        let nowIso = BackupManifestValidator.formatISO8601(Date())
        let startedAt = (obj["startedAt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : String($0.prefix(40)) } ?? nowIso
        let updatedAt = (obj["updatedAt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : String($0.prefix(40)) } ?? nowIso
        let originPresetName: String? = {
            guard let s = obj["originPresetName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return String(s.prefix(128))
        }()

        // Choices maps
        let missingCapChoices = parseChoiceMap(obj["missingCaptureChoices"])
        let missingCabChoices = parseChoiceMap(obj["missingCabChoices"])

        // Completed slots
        var completedSlots: [String: RestoreSlotOutcome] = [:]
        if case .object(let compObj)? = obj["completedSlots"] {
            for (k, v) in compObj.prefix(64) {
                guard let n = Int(k), (1...64).contains(n), case .object(let item) = v else { continue }
                let st = item["status"]?.stringValue.flatMap(RestoreSlotStatus.init(rawValue:)) ?? .failed
                let name = item["name"]?.stringValue.map { String($0.prefix(128)) }
                let warnings = (item["warnings"]?.arrayValue ?? []).prefix(32).compactMap { $0.stringValue }.map { String($0.prefix(300)) }.filter { !$0.isEmpty }
                let diffs = (item["diffs"]?.arrayValue ?? []).prefix(64).compactMap { $0.stringValue }.map { String($0.prefix(300)) }.filter { !$0.isEmpty }
                let errTrimmed = item["error"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let err: String? = (errTrimmed?.isEmpty == false) ? String(errTrimmed!.prefix(400)) : nil
                let retries = strictInt(item["retries"]) ?? 0
                completedSlots[String(n)] = RestoreSlotOutcome(status: st, name: name, warnings: warnings, diffs: diffs, error: err, retries: max(0, retries))
            }
        }

        // Expected preset names & empty slots
        var expectedPresetNames: [String: String?] = [:]
        if case .object(let namesObj)? = obj["expectedPresetNames"] {
            for (k, v) in namesObj.prefix(64) {
                guard let n = Int(k), (1...64).contains(n) else { continue }
                if case .string(let s) = v {
                    expectedPresetNames[String(n)] = String(s.prefix(128))
                } else {
                    expectedPresetNames[String(n)] = nil
                }
            }
        }
        var expectedEmptySlots: [Int] = []
        if case .array(let empArr)? = obj["expectedEmptySlots"] {
            var seen = Set<Int>()
            for v in empArr {
                if let n = strictInt(v), (1...64).contains(n), seen.insert(n).inserted {
                    expectedEmptySlots.append(n)
                }
            }
            expectedEmptySlots.sort()
        }

        // Persisted shared slot results & footswitch results (optional in Electron-written journals, strict if present)
        var slotResults: [RestoreSharedSlotResult] = []
        if let srVal = obj["slotResults"], srVal != .null {
            guard case .array(let arr) = srVal else {
                return .failure(RestoreJournalValidationError("Restore journal slotResults must be an array."))
            }
            for item in arr.prefix(64) {
                guard case .object(let d) = item,
                      case .string(let kindStr)? = d["kind"],
                      let kind = RestoreSharedSlotKind(rawValue: kindStr),
                      let slot = strictInt(d["slot"]), (1...25).contains(slot),
                      case .string(let name)? = d["name"],
                      case .bool(let ok)? = d["ok"] else {
                    return .failure(RestoreJournalValidationError("Restore journal slotResults contains an invalid entry."))
                }
                let warn = d["warning"]?.stringValue.map { String($0.prefix(300)) }
                let err = d["error"]?.stringValue.map { String($0.prefix(400)) }
                slotResults.append(RestoreSharedSlotResult(kind: kind, slot: slot, name: String(name.prefix(128)), ok: ok, warning: warn, error: err))
            }
        }

        var footswitchResults: [RestoreFootswitchResult] = []
        if let frVal = obj["footswitchResults"], frVal != .null {
            guard case .array(let arr) = frVal else {
                return .failure(RestoreJournalValidationError("Restore journal footswitchResults must be an array."))
            }
            for item in arr.prefix(16) {
                guard case .object(let d) = item,
                      case .string(let label)? = d["label"],
                      let preset = strictInt(d["preset"]), (1...64).contains(preset),
                      case .bool(let ok)? = d["ok"] else {
                    return .failure(RestoreJournalValidationError("Restore journal footswitchResults contains an invalid entry."))
                }
                let err = d["error"]?.stringValue.map { String($0.prefix(400)) }
                footswitchResults.append(RestoreFootswitchResult(label: String(label.prefix(16)), preset: preset, ok: ok, error: err))
            }
        }

        let reason = (obj["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)).map { String($0.prefix(400)) } ?? ""

        return .success(RestoreJournal(
            schemaVersion: RestoreJournal.currentSchemaVersion,
            backupId: bkId,
            runToken: runToken,
            backupSha256: sha,
            status: status,
            mode: mode,
            startedAt: startedAt,
            updatedAt: updatedAt,
            originPreset: originPreset,
            originPresetWasEmpty: boolVal("originPresetWasEmpty", default: false),
            originPresetName: originPresetName,
            originalMuteOutput: originalMuteOutput,
            muteConfirmed: boolVal("muteConfirmed", default: false),
            muteWasForcedOn: boolVal("muteWasForcedOn", default: false),
            muteRestored: boolVal("muteRestored", default: false),
            switchedAny: boolVal("switchedAny", default: false),
            restoreSlots: boolVal("restoreSlots", default: false),
            slotsDone: boolVal("slotsDone", default: false),
            restoreFootswitches: boolVal("restoreFootswitches", default: false),
            footswitchesDone: boolVal("footswitchesDone", default: false),
            applyExpression: boolVal("applyExpression", default: false),
            ensureEmptyCleared: boolVal("ensureEmptyCleared", default: true),
            missingCaptureChoices: missingCapChoices,
            missingCabChoices: missingCabChoices,
            targetSlots: targetSlots,
            pendingSlots: pendingSlots,
            currentSlot: currentSlot,
            completedSlots: completedSlots,
            expectedPresetNames: expectedPresetNames,
            expectedEmptySlots: expectedEmptySlots,
            slotResults: slotResults,
            footswitchResults: footswitchResults,
            reason: reason
        ))
    }

    /// Validates an in-memory `RestoreJournal` before persisting or resuming.
    public static func validate(_ journal: RestoreJournal, expectedBackupId: String) -> String? {
        guard journal.schemaVersion == RestoreJournal.currentSchemaVersion else {
            return "Unsupported restore journal schemaVersion \(journal.schemaVersion)."
        }
        guard BackupManifestValidator.isValidBackupID(journal.backupId), journal.backupId == expectedBackupId else {
            return "Restore journal backupId does not match “\(expectedBackupId)”."
        }
        guard isValidRunToken(journal.runToken) else {
            return "Restore journal runToken is invalid."
        }
        guard BackupManifestValidator.isValidSHA256(journal.backupSha256) else {
            return "Restore journal backupSha256 is invalid."
        }
        guard !journal.targetSlots.isEmpty, journal.targetSlots.count <= 64 else {
            return "Restore journal targetSlots must contain 1 to 64 slots."
        }
        let targetSet = Set(journal.targetSlots)
        guard targetSet.count == journal.targetSlots.count,
              journal.targetSlots.allSatisfy({ (1...64).contains($0) }) else {
            return "Restore journal targetSlots contains duplicate or out-of-range slots."
        }
        let pendingSet = Set(journal.pendingSlots)
        guard pendingSet.count == journal.pendingSlots.count,
              journal.pendingSlots.allSatisfy({ (1...64).contains($0) && targetSet.contains($0) }) else {
            return "Restore journal pendingSlots must be unique and strictly inside targetSlots."
        }
        if let cur = journal.currentSlot, !targetSet.contains(cur) {
            return "Restore journal currentSlot \(cur) is outside targetSlots."
        }
        if let orig = journal.originPreset, !(1...64).contains(orig) {
            return "Restore journal originPreset \(orig) is outside 1...64."
        }
        return nil
    }

    public static func toJSONValue(_ j: RestoreJournal) -> JSONValue {
        var compObj: [String: JSONValue] = [:]
        for (k, v) in j.completedSlots {
            var entry: [String: JSONValue] = [:]
            entry["status"] = .string(v.status.rawValue)
            entry["name"] = v.name.map(JSONValue.string) ?? .null
            entry["warnings"] = .array(v.warnings.map(JSONValue.string))
            entry["diffs"] = .array(v.diffs.map(JSONValue.string))
            entry["error"] = v.error.map(JSONValue.string) ?? .null
            entry["retries"] = .number(Double(v.retries))
            compObj[k] = .object(entry)
        }
        var expNamesObj: [String: JSONValue] = [:]
        for (k, v) in j.expectedPresetNames {
            expNamesObj[k] = v.map(JSONValue.string) ?? .null
        }
        var capChoices: [String: JSONValue] = [:]
        for (k, v) in j.missingCaptureChoices { capChoices[k] = .string(v.rawValue) }
        var cabChoices: [String: JSONValue] = [:]
        for (k, v) in j.missingCabChoices { cabChoices[k] = .string(v.rawValue) }

        let srArr: [JSONValue] = j.slotResults.map { r in
            var d: [String: JSONValue] = [:]
            d["kind"] = .string(r.kind.rawValue)
            d["slot"] = .number(Double(r.slot))
            d["name"] = .string(r.name)
            d["ok"] = .bool(r.ok)
            d["warning"] = r.warning.map(JSONValue.string) ?? .null
            d["error"] = r.error.map(JSONValue.string) ?? .null
            return .object(d)
        }
        let frArr: [JSONValue] = j.footswitchResults.map { r in
            var d: [String: JSONValue] = [:]
            d["label"] = .string(r.label)
            d["preset"] = .number(Double(r.preset))
            d["ok"] = .bool(r.ok)
            d["error"] = r.error.map(JSONValue.string) ?? .null
            return .object(d)
        }

        var root: [String: JSONValue] = [:]
        root["schemaVersion"] = .number(Double(j.schemaVersion))
        root["backupId"] = .string(j.backupId)
        root["runToken"] = .string(j.runToken)
        root["backupSha256"] = .string(j.backupSha256)
        root["status"] = .string(j.status.rawValue)
        root["mode"] = .string(j.mode.rawValue)
        root["startedAt"] = .string(j.startedAt)
        root["updatedAt"] = .string(j.updatedAt)
        root["originPreset"] = j.originPreset.map { .number(Double($0)) } ?? .null
        root["originPresetWasEmpty"] = .bool(j.originPresetWasEmpty)
        root["originPresetName"] = j.originPresetName.map(JSONValue.string) ?? .null
        root["originalMuteOutput"] = j.originalMuteOutput.map(JSONValue.bool) ?? .null
        root["muteConfirmed"] = .bool(j.muteConfirmed)
        root["muteWasForcedOn"] = .bool(j.muteWasForcedOn)
        root["muteRestored"] = .bool(j.muteRestored)
        root["switchedAny"] = .bool(j.switchedAny)
        root["restoreSlots"] = .bool(j.restoreSlots)
        root["slotsDone"] = .bool(j.slotsDone)
        root["restoreFootswitches"] = .bool(j.restoreFootswitches)
        root["footswitchesDone"] = .bool(j.footswitchesDone)
        root["applyExpression"] = .bool(j.applyExpression)
        root["ensureEmptyCleared"] = .bool(j.ensureEmptyCleared)
        root["missingCaptureChoices"] = .object(capChoices)
        root["missingCabChoices"] = .object(cabChoices)
        root["targetSlots"] = .array(j.targetSlots.map { .number(Double($0)) })
        root["pendingSlots"] = .array(j.pendingSlots.map { .number(Double($0)) })
        root["currentSlot"] = j.currentSlot.map { .number(Double($0)) } ?? .null
        root["completedSlots"] = .object(compObj)
        root["expectedPresetNames"] = .object(expNamesObj)
        root["expectedEmptySlots"] = .array(j.expectedEmptySlots.map { .number(Double($0)) })
        root["slotResults"] = .array(srArr)
        root["footswitchResults"] = .array(frArr)
        root["reason"] = .string(j.reason)
        return .object(root)
    }

    public static func encodeStrict(_ journal: RestoreJournal) throws -> Data {
        let data = Data((toJSONValue(journal).pretty + "\n").utf8)
        guard data.count <= RestorePlan.maxJournalBytes else {
            throw RestoreJournalValidationError("Restore journal exceeds the \(RestorePlan.maxJournalBytes)-byte limit.")
        }
        return data
    }

    private static func strictInt(_ v: JSONValue?) -> Int? {
        guard case .number(let d)? = v,
              d.isFinite, d == d.rounded(), d >= Double(Int.min), d <= Double(Int.max) else {
            return nil
        }
        return Int(d)
    }

    private static func parseChoiceMap(_ v: JSONValue?) -> [String: RestoreMissingChoice] {
        guard case .object(let obj)? = v else { return [:] }
        var out: [String: RestoreMissingChoice] = [:]
        for (k, rawVal) in obj.prefix(128) {
            let key = String(k.trimmingCharacters(in: .whitespacesAndNewlines).prefix(128))
            if !key.isEmpty, let s = rawVal.stringValue, let choice = RestoreMissingChoice(rawValue: s) {
                out[key] = choice
            }
        }
        return out
    }
}

// MARK: - Backup Validation, Pre-flight, and Dry-Run Models

public struct RestoreBackupSummary: Equatable, Sendable {
    public let exportedAt: String?
    public let firmware: String?
    public let complete: Bool
    public let counts: BackupCounts
    public let warnings: [String]
}

public struct RestoreValidatedBackup: Equatable, Sendable {
    public let backupId: String
    public let backupSha256: String
    public let backup: JSONValue
    public let manifest: BackupManifest
    public let warnings: [PresetFormatFinding]
    public let summary: RestoreBackupSummary
}

public struct RestoreBackupValidationFailure: Error, Equatable, Sendable {
    public let code: String
    public let error: String
    public let findings: [PresetFormatFinding]

    public init(code: String, error: String, findings: [PresetFormatFinding] = []) {
        self.code = code
        self.error = error
        self.findings = findings
    }
}

public struct RestorePreflightInput: Equatable, Sendable {
    public var connected: Bool
    public var busyReason: String?
    public var listReady: Bool
    public var listUnknownReason: String?
    public var dirty: Bool
    /// Strictly Bool? — nil if unreadable/pending/non-0-or-1.
    public var muteOutput: Bool?
    public var originPreset: Int
    public var unresolvedBackupRecoveryId: String?
    public var existingRestoreJournalId: String?
    public var isResume: Bool

    public init(
        connected: Bool,
        busyReason: String? = nil,
        listReady: Bool,
        listUnknownReason: String? = nil,
        dirty: Bool,
        muteOutput: Bool?,
        originPreset: Int,
        unresolvedBackupRecoveryId: String? = nil,
        existingRestoreJournalId: String? = nil,
        isResume: Bool = false
    ) {
        self.connected = connected
        self.busyReason = busyReason
        self.listReady = listReady
        self.listUnknownReason = listUnknownReason
        self.dirty = dirty
        self.muteOutput = muteOutput
        self.originPreset = originPreset
        self.unresolvedBackupRecoveryId = unresolvedBackupRecoveryId
        self.existingRestoreJournalId = existingRestoreJournalId
        self.isResume = isResume
    }
}

public struct RestorePreflightResult: Equatable, Sendable {
    public let ok: Bool
    public let code: RestorePreflightCode?
    public let message: String?
    public let originPreset: Int
    public let muteOutput: Bool?
}

public struct RestoreLocalIRInfo: Equatable, Sendable {
    public let md5: String
    public let filename: String
    public let bytes: Int
    public let format: WAVFormat?

    public init(md5: String, filename: String, bytes: Int, format: WAVFormat? = nil) {
        self.md5 = md5
        self.filename = filename
        self.bytes = bytes
        self.format = format
    }
}

public struct RestorePedalSnapshot: Sendable {
    public var captureSlots: [Int: String]
    public var cabSlots: [Int: String]
    public var library: Library?
    public var emptyPresets: Set<Int>       // 1-based (1...64)
    public var presetNames: [Int: String]   // 1-based (1...64)
    public var footswitches: [String: Int?] // IA/IB/IIA/IIB -> 1...64
    public var currentCaptureHash: String?
    public var currentCaptureSlot: Int?
    public var currentCabMic: String?
    public var currentCabPosition: Int?
    public var firmware: String?
    public var tempoIsGlobal: Bool
    public var externalMidiClock: Bool

    public init(
        captureSlots: [Int: String] = [:],
        cabSlots: [Int: String] = [:],
        library: Library? = nil,
        emptyPresets: Set<Int> = [],
        presetNames: [Int: String] = [:],
        footswitches: [String: Int?] = [:],
        currentCaptureHash: String? = nil,
        currentCaptureSlot: Int? = nil,
        currentCabMic: String? = nil,
        currentCabPosition: Int? = nil,
        firmware: String? = nil,
        tempoIsGlobal: Bool = false,
        externalMidiClock: Bool = false
    ) {
        self.captureSlots = captureSlots
        self.cabSlots = cabSlots
        self.library = library
        self.emptyPresets = emptyPresets
        self.presetNames = presetNames
        self.footswitches = footswitches
        self.currentCaptureHash = currentCaptureHash
        self.currentCaptureSlot = currentCaptureSlot
        self.currentCabMic = currentCabMic
        self.currentCabPosition = currentCabPosition
        self.firmware = firmware
        self.tempoIsGlobal = tempoIsGlobal
        self.externalMidiClock = externalMidiClock
    }

    public func toImportEnvironment() -> PresetImportEnvironment {
        let capNames = (1...25).map { captureSlots[$0] ?? "" }
        let cabNames = (1...5).map { cabSlots[$0] ?? "" }
        return PresetImportEnvironment(
            captureSlotNames: capNames,
            cabSlotNames: cabNames,
            library: library,
            currentCabMic: currentCabMic,
            currentCabPosition: currentCabPosition,
            firmware: firmware,
            tempoIsGlobal: tempoIsGlobal,
            externalMidiClock: externalMidiClock
        )
    }
}

public struct RestoreMissingCapture: Equatable, Sendable, Identifiable {
    public let key: String
    public let name: String
    public let hash: String?
    public let cloudId: String?
    public let inLibrary: Bool
    public var usedByPresets: [Int]
    public let defaultChoice: RestoreMissingChoice
    public var id: String { key }

    public init(
        key: String,
        name: String,
        hash: String? = nil,
        cloudId: String? = nil,
        inLibrary: Bool = false,
        usedByPresets: [Int] = [],
        defaultChoice: RestoreMissingChoice = .keep
    ) {
        self.key = key
        self.name = name
        self.hash = hash
        self.cloudId = cloudId
        self.inLibrary = inLibrary
        self.usedByPresets = usedByPresets
        self.defaultChoice = defaultChoice
    }
}

public struct RestoreMissingCab: Equatable, Sendable, Identifiable {
    public let key: String
    public let name: String
    public let source: String
    public let cloudId: String?
    public var wavMd5: String?
    public var localIr: RestoreLocalIRInfo?
    public let inLibrary: Bool
    public var usedByPresets: [Int]
    public let defaultChoice: RestoreMissingChoice
    public var id: String { key }

    public init(
        key: String,
        name: String,
        source: String,
        cloudId: String? = nil,
        wavMd5: String? = nil,
        localIr: RestoreLocalIRInfo? = nil,
        inLibrary: Bool = false,
        usedByPresets: [Int] = [],
        defaultChoice: RestoreMissingChoice = .keep
    ) {
        self.key = key
        self.name = name
        self.source = source
        self.cloudId = cloudId
        self.wavMd5 = wavMd5
        self.localIr = localIr
        self.inLibrary = inLibrary
        self.usedByPresets = usedByPresets
        self.defaultChoice = defaultChoice
    }
}

public struct RestoreCaptureSlotDiff: Equatable, Sendable, Identifiable {
    public let slot: Int
    public let backupName: String
    public let backupHash: String?
    public let currentName: String
    public let inLibrary: Bool
    public var id: Int { slot }
}

public struct RestoreCabSlotDiff: Equatable, Sendable, Identifiable {
    public let slot: Int
    public let backupName: String
    public let currentName: String
    public let nameDiffers: Bool
    public let backupMic: String?
    public let backupPosition: Int?
    public let inLibrary: Bool
    public var id: Int { slot }
}

public struct RestoreFootswitchDiff: Equatable, Sendable, Identifiable {
    public let label: String
    public let backupPreset: Int
    public let currentPreset: Int?
    public var id: String { label }
}

public struct RestoreDryRunResult: Equatable, Sendable {
    public let mode: RestoreMode
    public let summary: RestoreBackupSummary
    public let targetSlots: [Int]
    public let emptySlotsToDelete: [Int]
    public let emptySlotsAlreadyEmpty: [Int]
    public let skippedFailedSlots: [Int]
    public let missingCaptures: [RestoreMissingCapture]
    public let missingCabs: [RestoreMissingCab]
    public let captureSlotDiffs: [RestoreCaptureSlotDiff]
    public let cabSlotDiffs: [RestoreCabSlotDiff]
    public let footswitchDiffs: [RestoreFootswitchDiff]
    public let cabRelinkWarning: String
}

// MARK: - Read-Back Comparator & Unexpected Change Models

public struct RestoreActualPreset: Sendable {
    /// Fresh name from pedal metadata list (NEVER optimistic cached name).
    public var name: String?
    public var state: StateDump
    public var cab: CabSettings?
    /// Wire floats read back ONLY for switched-ON effects (never bypassed FX!).
    public var activeFXWireFloats: [Slot: [Float]]
    public var tempo: Double?
    public var expression: ExpressionAssignments?
    public var expressionFresh: Bool
    /// Set if the firmware normalized cabSlot -1 to a matching slot N.
    public var cabRelinkedFromUnlinked: Bool

    public init(
        name: String?,
        state: StateDump,
        cab: CabSettings? = nil,
        activeFXWireFloats: [Slot: [Float]] = [:],
        tempo: Double? = nil,
        expression: ExpressionAssignments? = nil,
        expressionFresh: Bool = false,
        cabRelinkedFromUnlinked: Bool = false
    ) {
        self.name = name
        self.state = state
        self.cab = cab
        self.activeFXWireFloats = activeFXWireFloats
        self.tempo = tempo
        self.expression = expression
        self.expressionFresh = expressionFresh
        self.cabRelinkedFromUnlinked = cabRelinkedFromUnlinked
    }
}

public struct RestoreCompareResult: Equatable, Sendable {
    public let status: RestoreSlotStatus
    public let diffs: [String]
    public let warnings: [String]
}

public struct RestoreUnexpectedSlotChange: Equatable, Sendable, Identifiable {
    public let slot: Int
    public let expected: String
    public let actual: String
    public var id: Int { slot }
}

// MARK: - Restore Options, Progress, Timing, and Result

public struct RestoreOptions: Equatable, Sendable {
    public var mode: RestoreMode
    public var selectedSlots: [Int]
    public var restoreSlots: Bool
    public var restoreFootswitches: Bool
    public var applyExpression: Bool
    public var ensureEmptyCleared: Bool
    public var missingCaptureChoices: [String: RestoreMissingChoice]
    public var missingCabChoices: [String: RestoreMissingChoice]
    public var allowUnexpectedChanges: Bool

    public init(
        mode: RestoreMode = .full,
        selectedSlots: [Int] = [],
        restoreSlots: Bool = false,
        restoreFootswitches: Bool = true,
        applyExpression: Bool = false,
        ensureEmptyCleared: Bool = true,
        missingCaptureChoices: [String: RestoreMissingChoice] = [:],
        missingCabChoices: [String: RestoreMissingChoice] = [:],
        allowUnexpectedChanges: Bool = false
    ) {
        self.mode = mode
        self.selectedSlots = selectedSlots
        self.restoreSlots = restoreSlots
        self.restoreFootswitches = restoreFootswitches
        self.applyExpression = applyExpression
        self.ensureEmptyCleared = ensureEmptyCleared
        self.missingCaptureChoices = missingCaptureChoices
        self.missingCabChoices = missingCabChoices
        self.allowUnexpectedChanges = allowUnexpectedChanges
    }
}

public struct RestoreProgress: Equatable, Sendable {
    public var phase: RestorePhase
    public var done: Int
    public var total: Int
    public var currentPreset: Int?
    public var presetName: String?
    public var message: String
    public var muteStatus: String?

    public init(
        phase: RestorePhase,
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

public struct RestoreTiming: Sendable {
    public var muteTimeoutSeconds: TimeInterval
    public var presetTimeoutSeconds: TimeInterval
    public var listTimeoutSeconds: TimeInterval

    public init(
        muteTimeoutSeconds: TimeInterval = 3.0,
        presetTimeoutSeconds: TimeInterval = 5.0,
        listTimeoutSeconds: TimeInterval = 10.0
    ) {
        self.muteTimeoutSeconds = muteTimeoutSeconds
        self.presetTimeoutSeconds = presetTimeoutSeconds
        self.listTimeoutSeconds = listTimeoutSeconds
    }
}

public struct RestoreRunResult: Equatable, Sendable {
    public var ok: Bool
    public var phase: RestorePhase
    public var code: String?
    public var error: String?
    public var backupId: String?
    public var runToken: String?
    public var mode: RestoreMode
    public var startedAt: String
    public var finishedAt: String
    public var totalSlots: Int
    public var completedCount: Int
    public var pendingSlots: [Int]
    public var counts: RestoreSummaryCounts
    public var slotOutcomes: [RestoreSlotOutcomeRow]
    public var slotResults: [RestoreSharedSlotResult]
    public var footswitchResults: [RestoreFootswitchResult]
    public var unexpectedChanges: [RestoreUnexpectedSlotChange]
    public var switchedAny: Bool
    public var originPreset: Int
    public var originVerified: Bool
    public var originSkippedEmpty: Bool
    public var originWarning: String?
    public var originalMuteOutput: Bool?
    public var muteConfirmedOn: Bool
    public var muteWasForcedOn: Bool
    public var muteRestored: Bool
    public var muteRestoreWarning: String?
    public var pauseState: String?
    public var pauseReason: String?
    public var journalCleared: Bool

    public init(
        ok: Bool,
        phase: RestorePhase,
        code: String? = nil,
        error: String? = nil,
        backupId: String? = nil,
        runToken: String? = nil,
        mode: RestoreMode = .full,
        startedAt: String = "",
        finishedAt: String = "",
        totalSlots: Int = 0,
        completedCount: Int = 0,
        pendingSlots: [Int] = [],
        counts: RestoreSummaryCounts = RestoreSummaryCounts(),
        slotOutcomes: [RestoreSlotOutcomeRow] = [],
        slotResults: [RestoreSharedSlotResult] = [],
        footswitchResults: [RestoreFootswitchResult] = [],
        unexpectedChanges: [RestoreUnexpectedSlotChange] = [],
        switchedAny: Bool = false,
        originPreset: Int = 0,
        originVerified: Bool = false,
        originSkippedEmpty: Bool = false,
        originWarning: String? = nil,
        originalMuteOutput: Bool? = nil,
        muteConfirmedOn: Bool = false,
        muteWasForcedOn: Bool = false,
        muteRestored: Bool = false,
        muteRestoreWarning: String? = nil,
        pauseState: String? = nil,
        pauseReason: String? = nil,
        journalCleared: Bool = false
    ) {
        self.ok = ok
        self.phase = phase
        self.code = code
        self.error = error
        self.backupId = backupId
        self.runToken = runToken
        self.mode = mode
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.totalSlots = totalSlots
        self.completedCount = completedCount
        self.pendingSlots = pendingSlots
        self.counts = counts
        self.slotOutcomes = slotOutcomes
        self.slotResults = slotResults
        self.footswitchResults = footswitchResults
        self.unexpectedChanges = unexpectedChanges
        self.switchedAny = switchedAny
        self.originPreset = originPreset
        self.originVerified = originVerified
        self.originSkippedEmpty = originSkippedEmpty
        self.originWarning = originWarning
        self.originalMuteOutput = originalMuteOutput
        self.muteConfirmedOn = muteConfirmedOn
        self.muteWasForcedOn = muteWasForcedOn
        self.muteRestored = muteRestored
        self.muteRestoreWarning = muteRestoreWarning
        self.pauseState = pauseState
        self.pauseReason = pauseReason
        self.journalCleared = journalCleared
    }
}

// MARK: - RestorePlan Pure Logic

public enum RestorePlan {
    public static let cabRelinkWarning = "Loading or saving Preset 1 or any preset with an unlinked cab slot (-1) can cause Nano Cortex firmware to normalize cabSlot -1 to a matching cab slot (N). If that occurs during read-back verification, it is recorded as verified with a warning rather than a fatal error."
    public static let pausedBannerText = "Restore paused — Mute Guitar Output may still be ON. Choose Resume Remaining or Restore Mute & Stop."
    public static let float32Tolerance: Double = 1e-4
    public static let tempoTolerance23: Double = 0.05
    public static let maxJournalBytes: Int = 1 * 1024 * 1024
    public static let maxReportBytes: Int = 2 * 1024 * 1024

    public static func sameName(_ a: String?, _ b: String?) -> Bool {
        let x = (a ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let y = (b ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !x.isEmpty && x == y
    }

    public static func trimUtf8Bytes(_ str: String, maxBytes: Int) -> String {
        var out = ""
        for ch in str {
            let candidate = out + String(ch)
            if candidate.utf8.count > maxBytes { break }
            out = candidate
        }
        return out
    }

    public static func normalizeHash(_ value: String?) -> String? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              BackupManifestValidator.isValidSHA256(raw) else { return nil }
        return raw
    }

    public static func normalizeMD5(_ value: String?) -> String? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              raw.utf8.count == 32,
              raw.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else {
            return nil
        }
        return raw
    }

    public static func captureKey(for captureObj: JSONValue?) -> String {
        guard let captureObj, case .object = captureObj else { return "" }
        if let h = normalizeHash(captureObj["hash"]?.stringValue) {
            return "hash:\(h)"
        }
        let n = (captureObj["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return n.isEmpty ? "" : "name:\(n)"
    }

    public static func cabKey(for cabObj: JSONValue?) -> String {
        guard let cabObj, case .object = cabObj else { return "" }
        let n = (cabObj["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return n.isEmpty ? "" : "cab:\(n)"
    }

    /// Strictly validates a loaded backup + manifest BEFORE dry-run or restore (fail closed!).
    public static func validateBackupForRestore(
        backupId: String?,
        backup: JSONValue?,
        rawBackupData: Data? = nil,
        manifest: BackupManifest?,
        manifestValid: Bool,
        digestVerified: Bool,
        manifestError: String? = nil,
        checker: NanoPresetChecker = .shared
    ) -> Result<RestoreValidatedBackup, RestoreBackupValidationFailure> {
        guard let backup, case .object = backup else {
            return .failure(RestoreBackupValidationFailure(
                code: "backup_missing",
                error: "Backup data is missing or unreadable.",
                findings: []
            ))
        }
        guard manifestValid, let manifest else {
            return .failure(RestoreBackupValidationFailure(
                code: "manifest_invalid",
                error: "Cannot restore: backup manifest is missing or invalid (\(manifestError ?? "integrity not verified")).",
                findings: []
            ))
        }
        if manifest.state == .inProgress || manifest.inProgress {
            return .failure(RestoreBackupValidationFailure(
                code: "backup_in_progress",
                error: "Cannot restore: this backup is still marked in progress and has no finalized SHA-256 digest.",
                findings: []
            ))
        }
        guard let sha = manifest.backupSha256,
              BackupManifestValidator.isValidSHA256(sha),
              digestVerified else {
            return .failure(RestoreBackupValidationFailure(
                code: "digest_unverified",
                error: "Cannot restore: backup SHA-256 digest could not be verified (\(manifestError ?? "missing or malformed digest")).",
                findings: []
            ))
        }
        let effectiveId = backupId ?? manifest.backupId
        guard BackupManifestValidator.isValidBackupID(effectiveId) else {
            return .failure(RestoreBackupValidationFailure(
                code: "backup_id_invalid",
                error: "Cannot restore: backup folder identifier is invalid.",
                findings: []
            ))
        }

        let payloadData = rawBackupData ?? Data((backup.pretty + "\n").utf8)
        let checked = checker.check(payloadData)
        guard checked.ok, checked.kind == .backup else {
            let msg = checked.errors.map { ($0.path.isEmpty ? "" : "\($0.path): ") + $0.message }.joined(separator: " ")
            return .failure(RestoreBackupValidationFailure(
                code: "format_invalid",
                error: "Cannot restore: \(msg.isEmpty ? "Backup failed format validation." : msg)",
                findings: checked.errors
            ))
        }
        guard let presetsArr = backup["presets"]?.arrayValue, !presetsArr.isEmpty else {
            return .failure(RestoreBackupValidationFailure(
                code: "backup_empty",
                error: "Cannot restore: backup contains no preset entries.",
                findings: []
            ))
        }

        var counts = BackupCounts()
        for e in presetsArr {
            switch e["status"]?.stringValue {
            case "ok": counts.ok += 1
            case "empty": counts.empty += 1
            case "partial": counts.partial += 1
            case "failed": counts.failed += 1
            default: break
            }
        }
        let exportedAt = backup["origin"]?["exportedAt"]?.stringValue ?? manifest.finishedAt ?? manifest.startedAt
        let firmware = backup["origin"]?["firmware"]?.stringValue ?? manifest.firmware
        let complete = backup["complete"]?.boolValue ?? false
        let warningStrings = checked.warnings.map { ($0.path.isEmpty ? "" : "\($0.path): ") + $0.message }

        return .success(RestoreValidatedBackup(
            backupId: effectiveId,
            backupSha256: sha,
            backup: backup,
            manifest: manifest,
            warnings: checked.warnings,
            summary: RestoreBackupSummary(
                exportedAt: exportedAt,
                firmware: firmware,
                complete: complete,
                counts: counts,
                warnings: warningStrings
            )
        ))
    }

    public static func checkPreflight(_ input: RestorePreflightInput) -> RestorePreflightResult {
        if !input.connected {
            return RestorePreflightResult(ok: false, code: .disconnected, message: "Connect your Nano Cortex before restoring a backup.", originPreset: 0, muteOutput: nil)
        }
        if let busy = input.busyReason, !busy.isEmpty {
            return RestorePreflightResult(ok: false, code: .busy, message: busy, originPreset: 0, muteOutput: nil)
        }
        if !input.isResume, let existingId = input.existingRestoreJournalId, !existingId.isEmpty {
            return RestorePreflightResult(
                ok: false,
                code: .journalConflict,
                message: "A previous restore session (\(existingId)) is still paused. Resume Remaining or choose Restore Mute & Stop from the recovery banner before starting a new restore.",
                originPreset: 0,
                muteOutput: nil
            )
        }
        if let unresolvedId = input.unresolvedBackupRecoveryId, !unresolvedId.isEmpty {
            return RestorePreflightResult(
                ok: false,
                code: .unresolvedRecovery,
                message: "Resolve or dismiss the previous interrupted backup banner (\(unresolvedId)) before starting a restore.",
                originPreset: 0,
                muteOutput: nil
            )
        }
        if !input.listReady {
            let why = input.listUnknownReason ?? "The preset list and positions have not finished reading from the pedal yet. Wait a moment or click Refresh."
            return RestorePreflightResult(ok: false, code: .listUnknown, message: why, originPreset: 0, muteOutput: nil)
        }
        if input.dirty {
            return RestorePreflightResult(
                ok: false,
                code: .dirty,
                message: "Save or discard your unsaved edits first: restoring switches and overwrites presets, which would discard unsaved edits.",
                originPreset: 0,
                muteOutput: nil
            )
        }
        guard let muteOut = input.muteOutput else {
            return RestorePreflightResult(
                ok: false,
                code: .muteUnreadable,
                message: "Mute Guitar Output could not be read from the pedal yet. Wait a moment or open Settings → Device and try again.",
                originPreset: 0,
                muteOutput: nil
            )
        }
        guard (1...64).contains(input.originPreset) else {
            return RestorePreflightResult(
                ok: false,
                code: .listUnknown,
                message: "The currently loaded preset is not known yet. Wait a moment or click Refresh.",
                originPreset: 0,
                muteOutput: nil
            )
        }
        return RestorePreflightResult(ok: true, code: nil, message: nil, originPreset: input.originPreset, muteOutput: muteOut)
    }

    /// Dry-run diff & conflict analyzer: compares backup against the connected pedal BEFORE writing a single byte.
    public static func analyzeDryRun(
        backup: JSONValue,
        pedal: RestorePedalSnapshot,
        localIrMap: [String: RestoreLocalIRInfo] = [:],
        mode: RestoreMode = .full,
        selectedSlots: Set<Int>? = nil,
        formatWarnings: [String] = []
    ) -> RestoreDryRunResult {
        var byNum: [Int: JSONValue] = [:]
        var counts = BackupCounts()
        for entry in backup["presets"]?.arrayValue ?? [] {
            if let n = entry["number"]?.intValue, (1...64).contains(n) {
                byNum[n] = entry
            }
            switch entry["status"]?.stringValue {
            case "ok": counts.ok += 1
            case "empty": counts.empty += 1
            case "partial": counts.partial += 1
            case "failed": counts.failed += 1
            default: break
            }
        }

        let wantedNums: [Int]
        if mode == .selected, let selectedSlots {
            wantedNums = selectedSlots.filter { (1...64).contains($0) && byNum[$0] != nil }.sorted()
        } else {
            wantedNums = byNum.keys.sorted()
        }

        let libAllCaps = (pedal.library?.factoryCaptures ?? []) + (pedal.library?.userCaptures ?? [])
        let libAllIrs = (pedal.library?.factoryIRs ?? []) + (pedal.library?.userIRs ?? [])

        func slotHasCaptureName(_ name: String) -> Bool {
            guard !name.isEmpty else { return false }
            return pedal.captureSlots.values.contains { sameName($0, name) }
        }
        func slotHasCabName(_ name: String) -> Bool {
            guard !name.isEmpty else { return false }
            return pedal.cabSlots.values.contains { sameName($0, name) }
        }

        var missingCapOrder: [String] = []
        var missingCapMap: [String: RestoreMissingCapture] = [:]
        var missingCabOrder: [String] = []
        var missingCabMap: [String: RestoreMissingCab] = [:]
        var toDelete: [Int] = []
        var alreadyEmpty: [Int] = []
        var skippedFailed: [Int] = []
        var targetSlots: [Int] = []

        for n in wantedNums {
            guard let entry = byNum[n] else { continue }
            let status = entry["status"]?.stringValue ?? ""
            if status == "failed" || (status != "empty" && (entry["preset"] == nil || entry["preset"] == .null)) {
                skippedFailed.append(n)
                continue
            }
            targetSlots.append(n)
            if status == "empty" {
                if !pedal.emptyPresets.contains(n) { toDelete.append(n) }
                else { alreadyEmpty.append(n) }
                continue
            }

            let preset = entry["preset"]
            // Missing capture check (hash first, then exact name; zero capture files ever stored!)
            if let cap = preset?["capture"], cap["on"]?.boolValue == true {
                let wantHash = normalizeHash(cap["hash"]?.stringValue)
                let wantName = (cap["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                var foundInSlot = false
                var inLibrary = false

                if let wantHash {
                    if normalizeHash(pedal.currentCaptureHash) == wantHash, pedal.currentCaptureSlot != nil {
                        foundInSlot = true
                    }
                    if let libByHash = libAllCaps.first(where: { normalizeHash($0.hash) == wantHash }) {
                        inLibrary = true
                        if slotHasCaptureName(libByHash.name) { foundInSlot = true }
                    }
                }
                if !foundInSlot && !wantName.isEmpty {
                    if slotHasCaptureName(wantName) {
                        foundInSlot = true
                    } else if !inLibrary && libAllCaps.contains(where: { sameName($0.name, wantName) }) {
                        inLibrary = true
                    }
                }

                if !foundInSlot {
                    let key = captureKey(for: cap)
                    if !key.isEmpty {
                        if var existing = missingCapMap[key] {
                            if !existing.usedByPresets.contains(n) { existing.usedByPresets.append(n) }
                            missingCapMap[key] = existing
                        } else {
                            let display = !wantName.isEmpty ? wantName : (wantHash.map { String($0.prefix(12)) + "…" } ?? "Unnamed capture")
                            missingCapOrder.append(key)
                            missingCapMap[key] = RestoreMissingCapture(
                                key: key,
                                name: display,
                                hash: wantHash,
                                cloudId: LibraryCore.normalizedCloudUUID(cap["cloudId"]?.stringValue),
                                inLibrary: inLibrary,
                                usedByPresets: [n],
                                defaultChoice: .keep
                            )
                        }
                    }
                }
            }

            // Missing cab/IR check (exact name match)
            if let cab = preset?["cab"], cab["on"]?.boolValue == true {
                let wantName = (cab["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let foundInSlot = !wantName.isEmpty && slotHasCabName(wantName)
                let inLibrary = !foundInSlot && !wantName.isEmpty && libAllIrs.contains(where: { sameName($0.name, wantName) })
                if !foundInSlot && !wantName.isEmpty {
                    let key = cabKey(for: cab)
                    let wavMd5 = normalizeMD5(cab["wav"]?["md5"]?.stringValue)
                    let localIr = localIrMap[key] ?? wavMd5.flatMap { localIrMap["md5:\($0)"] }
                    if var existing = missingCabMap[key] {
                        if !existing.usedByPresets.contains(n) { existing.usedByPresets.append(n) }
                        if existing.localIr == nil, let localIr { existing.localIr = localIr }
                        if existing.wavMd5 == nil, let wavMd5 { existing.wavMd5 = wavMd5 }
                        missingCabMap[key] = existing
                    } else {
                        missingCabOrder.append(key)
                        missingCabMap[key] = RestoreMissingCab(
                            key: key,
                            name: wantName,
                            source: cab["source"]?.stringValue ?? "unknown",
                            cloudId: LibraryCore.normalizedCloudUUID(cab["cloudId"]?.stringValue),
                            wavMd5: wavMd5 ?? localIr?.md5,
                            localIr: localIr,
                            inLibrary: inLibrary,
                            usedByPresets: [n],
                            defaultChoice: .keep
                        )
                    }
                }
            }
        }

        // Shared capture slots diffs (OFF by default)
        var capSlotDiffs: [RestoreCaptureSlotDiff] = []
        for cs in backup["pedal"]?["captureSlots"]?.arrayValue ?? [] {
            guard let slot = cs["slot"]?.intValue, (1...25).contains(slot),
                  let name = cs["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
            let curName = (pedal.captureSlots[slot] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !sameName(curName, name) {
                let wantHash = normalizeHash(cs["hash"]?.stringValue)
                let inLib = (wantHash != nil && libAllCaps.contains { normalizeHash($0.hash) == wantHash })
                    || libAllCaps.contains { sameName($0.name, name) }
                capSlotDiffs.append(RestoreCaptureSlotDiff(
                    slot: slot,
                    backupName: name,
                    backupHash: wantHash,
                    currentName: curName.isEmpty ? "(empty)" : curName,
                    inLibrary: inLib
                ))
            }
        }

        // Shared cab slots diffs (OFF by default)
        var cabSlotDiffs: [RestoreCabSlotDiff] = []
        for bs in backup["pedal"]?["cabSlots"]?.arrayValue ?? [] {
            guard let slot = bs["slot"]?.intValue, (1...5).contains(slot),
                  let name = bs["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
            let curName = (pedal.cabSlots[slot] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let nameDiffers = !sameName(curName, name)
            let isFactory = bs["source"]?.stringValue == "factory"
            let bkMic = isFactory ? bs["mic"]?.stringValue : nil
            let bkPos = isFactory ? bs["position"]?.intValue : nil
            let hasMicTarget = isFactory && bkMic != nil && bkPos != nil
            if nameDiffers || hasMicTarget {
                let inLib = libAllIrs.contains { sameName($0.name, name) }
                cabSlotDiffs.append(RestoreCabSlotDiff(
                    slot: slot,
                    backupName: name,
                    currentName: curName.isEmpty ? "(empty)" : curName,
                    nameDiffers: nameDiffers,
                    backupMic: hasMicTarget ? bkMic : nil,
                    backupPosition: hasMicTarget ? bkPos : nil,
                    inLibrary: inLib
                ))
            }
        }

        // Footswitch diffs
        var fsDiffs: [RestoreFootswitchDiff] = []
        let bkFs = backup["pedal"]?["footswitches"]
        for label in ["IA", "IB", "IIA", "IIB"] {
            guard let want = bkFs?[label]?.intValue, (1...64).contains(want) else { continue }
            let cur = pedal.footswitches[label] ?? nil
            if cur != want {
                fsDiffs.append(RestoreFootswitchDiff(label: label, backupPreset: want, currentPreset: cur))
            }
        }

        let summary = RestoreBackupSummary(
            exportedAt: backup["origin"]?["exportedAt"]?.stringValue,
            firmware: backup["origin"]?["firmware"]?.stringValue,
            complete: backup["complete"]?.boolValue ?? false,
            counts: counts,
            warnings: formatWarnings
        )

        return RestoreDryRunResult(
            mode: mode,
            summary: summary,
            targetSlots: targetSlots,
            emptySlotsToDelete: toDelete,
            emptySlotsAlreadyEmpty: alreadyEmpty,
            skippedFailedSlots: skippedFailed,
            missingCaptures: missingCapOrder.compactMap { missingCapMap[$0] },
            missingCabs: missingCabOrder.compactMap { missingCabMap[$0] },
            captureSlotDiffs: capSlotDiffs,
            cabSlotDiffs: cabSlotDiffs,
            footswitchDiffs: fsDiffs,
            cabRelinkWarning: cabRelinkWarning
        )
    }

    /// Exact Phase D read-back comparator (§6.5):
    ///   - ±0 for integer/byte/enum controls (amp, capture.volume.raw, gate.reduction.raw, expression, option switches)
    ///   - ±1e-4 for float32 0...1 controls (cab level/HPF/LPF raw, active FX param raw)
    ///   - ±0.05 BPM tempo on NanOS 2.3+, ±0 pre-2.3
    ///   - Exact UTF-8 name match (trimmed to 64 bytes)
    ///   - cabSlot -1 -> N normalization logged as `verifiedWithWarnings` (NOT fatal mismatch!)
    ///   - Bypassed unread FX slots & unknown newer FX & skipped missing refs intentionally ignored (zero type-137 reads!)
    public static func compareRestoredPreset(
        expectedPreset: JSONValue,
        plan: PresetImportPlan,
        applyCabMic: Bool,
        applyExpression: Bool,
        actual: RestoreActualPreset,
        fwAtLeast23: Bool
    ) -> RestoreCompareResult {
        var diffs: [String] = []
        var warnings: [String] = []
        let st = actual.state

        // 1. Preset name (exact UTF-8 trimmed to 64 bytes, from fresh metadata list)
        let wantName = trimUtf8Bytes((expectedPreset["name"]?.stringValue ?? plan.presetName).trimmingCharacters(in: .whitespacesAndNewlines), maxBytes: 64)
        if let actualName = actual.name {
            let gotName = trimUtf8Bytes(actualName.trimmingCharacters(in: .whitespacesAndNewlines), maxBytes: 64)
            if gotName != wantName {
                diffs.append("Preset name read back as “\(gotName)” (expected “\(wantName)”).")
            }
        } else {
            diffs.append("Preset name could not be verified from fresh metadata list (expected “\(wantName)”).")
        }

        // 2. Gate (±0 bool & integer raw)
        if st.gateOn != plan.gateOn {
            diffs.append("Gate is \(st.gateOn ? "on" : "off") (expected \(plan.gateOn ? "on" : "off")).")
        }
        if let f = st.gate.value {
            let gotRaw = Int((Double(f) * 255.0).rounded())
            if gotRaw != plan.gateReductionRaw {
                diffs.append("Gate reduction raw read back as \(gotRaw) (expected \(plan.gateReductionRaw)).")
            }
        } else {
            diffs.append("Gate reduction could not be verified from read-back.")
        }

        // 3. Amp knobs (±0 byte)
        let actualAmp: [AmpKnob: Int] = [.gain: st.gain, .level: st.level, .bass: st.bass, .mid: st.mid, .treble: st.treble]
        for knob in AmpKnob.allCases {
            if let want = plan.ampRaw[knob], let got = actualAmp[knob], got != want {
                diffs.append("Amp \(knob.rawValue) raw read back as \(got) (expected \(want)).")
            }
        }

        // 4. Capture (±0 volume raw, exact on/off & name)
        switch plan.capture {
        case .bypass:
            if st.captureOn {
                diffs.append("Capture is on (expected off).")
            }
        case .selectSlot(_, let name):
            if !st.captureOn {
                diffs.append("Capture is off (expected on “\(name)”).")
            } else if !name.isEmpty {
                if st.captureName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    diffs.append("Capture name could not be verified from read-back.")
                } else if !sameName(st.captureName, name) {
                    diffs.append("Capture read back as “\(st.captureName)” (expected “\(name)”).")
                }
            }
        case .missing:
            if plan.missingCapturePolicy == .bypass && st.captureOn {
                diffs.append("Capture is on (expected off).")
            }
        }
        if st.captureVolumeRaw != plan.captureVolumeRaw {
            diffs.append("Capture volume raw read back as \(st.captureVolumeRaw) (expected \(plan.captureVolumeRaw)).")
        }

        // 5. Cab / IR + firmware cabSlot -1 -> N normalization warning (NOT mismatch!)
        let wantCabOn: Bool
        switch plan.cab {
        case .selectSlot(_, let name, let mic, let position, let isFactory):
            wantCabOn = true
            if !st.cabOn {
                diffs.append("Cab / IR is off (expected on “\(name)”).")
            } else {
                let gotCabName = st.irShortName.isEmpty ? (actual.cab?.name ?? "") : st.irShortName
                if !name.isEmpty {
                    if gotCabName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        diffs.append("Cab / IR name could not be verified from read-back.")
                    } else if !sameName(gotCabName, name) {
                        diffs.append("Cab / IR read back as “\(gotCabName)” (expected “\(name)”).")
                    }
                }
                // Detect firmware cabSlot -1 -> N normalization (logged as verified_with_warnings, NOT fatal!)
                let expectedUnlinked = (expectedPreset["cab"]?["slotHint"] == nil || expectedPreset["cab"]?["slotHint"] == .null)
                    && (expectedPreset["cab"]?["fromLibrary"]?.boolValue != true)
                let gotSlot = st.cabFromLibrary ? 0 : st.cabSlot
                if (expectedUnlinked && gotSlot >= 1) || actual.cabRelinkedFromUnlinked {
                    if name.isEmpty || sameName(gotCabName, name) {
                        warnings.append("Firmware relinked cabSlot from -1 to slot \(gotSlot) (“\(gotCabName.isEmpty ? name : gotCabName)”).")
                    }
                }
                let expectMicPos = isFactory && (!plan.cabMicDiffers || applyCabMic)
                if expectMicPos {
                    let gotMic = actual.cab?.mic ?? st.cabMicAndPosition?.mic
                    let gotPos = actual.cab?.position ?? st.cabMicAndPosition?.position
                    if let mic {
                        if let gotMic, !gotMic.isEmpty {
                            if !sameName(gotMic, mic) {
                                diffs.append("Cab microphone read back as “\(gotMic)” (expected “\(mic)”).")
                            }
                        } else {
                            diffs.append("Cab microphone could not be verified from read-back (expected “\(mic)”).")
                        }
                    }
                    if let position {
                        if let gotPos {
                            if gotPos != position {
                                diffs.append("Cab mic position read back as \(gotPos) (expected \(position)).")
                            }
                        } else {
                            diffs.append("Cab mic position could not be verified from read-back (expected position \(position)).")
                        }
                    }
                }
            }
        case .bypass:
            wantCabOn = false
            if st.cabOn {
                diffs.append("Cab / IR is on (expected off).")
            }
        case .missing:
            wantCabOn = false
            if plan.missingCabPolicy == .bypass && st.cabOn {
                diffs.append("Cab / IR is on (expected off).")
            }
        }

        // Cab tone float32 0...1 controls (±1e-4 tolerance!)
        if !plan.applyCabTone {   // unread in the backup: nothing was sent, so there is nothing to compare
            warnings.append("Cab level and filters were unread in the backup, so they were not restored; the pedal’s own values were kept.")
        } else if wantCabOn {
            if let c = actual.cab {
                let gotLvl = Double(c.levelNorm ?? Float(Cab.levelDbToNormalized(c.levelDb)))
                let gotHp = Double(c.highPassNorm ?? Float(Cab.highPassToNormalized(c.highPassHz)))
                let gotLp = Double(c.lowPassNorm ?? Float(Cab.lowPassToNormalized(c.lowPassHz)))
                if abs(gotLvl - Double(plan.cabLevelNorm)) > float32Tolerance {
                    diffs.append(String(format: "Cab level raw read back as %.6f (expected %.6f).", gotLvl, Double(plan.cabLevelNorm)))
                }
                if abs(gotHp - Double(plan.cabHighPassNorm)) > float32Tolerance {
                    diffs.append(String(format: "Cab high pass raw read back as %.6f (expected %.6f).", gotHp, Double(plan.cabHighPassNorm)))
                }
                if abs(gotLp - Double(plan.cabLowPassNorm)) > float32Tolerance {
                    diffs.append(String(format: "Cab low pass raw read back as %.6f (expected %.6f).", gotLp, Double(plan.cabLowPassNorm)))
                }
            } else {
                diffs.append("Cab level and filters could not be verified (no fresh cab settings reply).")
            }
        }

        // 6. Effects (ZERO type-137 expected for bypassed FX; ±1e-4 float32 for active FX params, ±0 enum!)
        for slot in Slot.allCases {
            guard let action = plan.effects[slot] else { continue }
            let got = st.fx[slot.rawValue]
            switch action {
            case .skipNewer(let id):
                warnings.append("\(slot.rawValue): skipped unknown newer-firmware effect (id \(id)).")
            case .empty:
                if got?.on == true {
                    diffs.append("\(slot.rawValue) is still on (expected empty / off).")
                } else if let hex = got?.modelIdHex {
                    let modelName = Models.byId(hex, in: slot.rawValue)?.name ?? "0x\(hex)"
                    warnings.append("\(slot.rawValue): switched off (firmware keeps existing model “\(modelName)” when bypassed).")
                }
            case .apply(let model, let on, let unread, let expWire, _):
                if got?.on != on {
                    diffs.append("\(slot.rawValue) (“\(model.name)”) is \((got?.on == true) ? "on" : "off") (expected \(on ? "on" : "off")).")
                }
                if let expHex = model.idHex, got?.modelIdHex != expHex {
                    let gotName = got?.modelIdHex.flatMap { Models.byId($0, in: slot.rawValue)?.name } ?? (got?.modelIdHex ?? "None")
                    diffs.append("\(slot.rawValue) model read back as “\(gotName)” (expected “\(model.name)”).")
                }
                // ONLY verify params on switched-ON, non-unread FX slots (bypassed FX are NEVER queried!)
                if on && !unread && !model.params.isEmpty {
                    guard let gotWire = actual.activeFXWireFloats[slot] else {
                        diffs.append("\(slot.rawValue) (“\(model.name)”) parameters could not be verified (no fresh reply).")
                        continue
                    }
                    if gotWire.count < model.params.count {
                        diffs.append("\(slot.rawValue) (“\(model.name)”) parameter read-back incomplete (\(gotWire.count) of \(model.params.count)).")
                    }
                    for p in model.params where p.wireIndex < expWire.count {
                        guard p.wireIndex < gotWire.count else {
                            diffs.append("\(slot.rawValue) \(model.name) \(p.name) missing from read-back.")
                            continue
                        }
                        if case .options(let opts)? = p.meta {
                            let expIdx = opts.count > 1 ? Int((Double(expWire[p.wireIndex]) * Double(opts.count - 1)).rounded()) : 0
                            let gotIdx = opts.count > 1 ? Int((Double(gotWire[p.wireIndex]) * Double(opts.count - 1)).rounded()) : 0
                            if gotIdx != expIdx {
                                diffs.append("\(slot.rawValue) \(model.name) \(p.name) read back as option \(gotIdx) (expected \(expIdx)).")
                            }
                        } else {
                            let delta = abs(Double(gotWire[p.wireIndex]) - Double(expWire[p.wireIndex]))
                            if delta > float32Tolerance {
                                diffs.append(String(format: "%@ %@ %@ raw read back as %.6f (expected %.6f).", slot.rawValue, model.name, p.name, Double(gotWire[p.wireIndex]), Double(expWire[p.wireIndex])))
                            }
                        }
                    }
                }
            }
        }

        // 7. Tempo (±0.05 BPM on 2.3+, exact integer pre-2.3)
        if plan.applyTempo {
            if let gotTempo = actual.tempo, gotTempo.isFinite {
                let tol = fwAtLeast23 ? tempoTolerance23 : 0.0
                if abs(gotTempo - plan.tempoBpm) > tol {
                    diffs.append("Tempo read back as \(Tempo23.format(gotTempo)) BPM (expected \(Tempo23.format(plan.tempoBpm)) BPM).")
                }
            } else {
                diffs.append("Tempo could not be verified from read-back.")
            }
        }

        // 8. Expression (ONLY verified when user opted in!)
        if applyExpression, let exp = plan.expression {
            if !actual.expressionFresh || actual.expression == nil {
                diffs.append("Expression assignments could not be verified (no fresh reply).")
            } else if let gotExp = actual.expression, gotExp != exp {
                diffs.append("Expression assignments differed on read-back (\(gotExp.count) vs expected \(exp.count)).")
            }
        }

        let status: RestoreSlotStatus = !diffs.isEmpty ? .mismatch : (!warnings.isEmpty ? .verifiedWithWarnings : .verified)
        return RestoreCompareResult(status: status, diffs: diffs, warnings: warnings)
    }

    /// Detects unexpected pedal changes on remaining pending slots before resuming a paused restore.
    public static func detectUnexpectedPedalChanges(
        journal: RestoreJournal,
        currentPresetNames: [Int: String],
        currentEmptySet: Set<Int>
    ) -> [RestoreUnexpectedSlotChange] {
        let expEmpty = Set(journal.expectedEmptySlots)
        var changed: [RestoreUnexpectedSlotChange] = []
        for slot in journal.pendingSlots {
            let wasEmpty = expEmpty.contains(slot)
            let nowEmpty = currentEmptySet.contains(slot)
            let prevName = journal.expectedPresetNames[String(slot)] ?? nil
            let trimmedNow = currentPresetNames[slot]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let nowName: String? = nowEmpty ? nil : ((trimmedNow?.isEmpty == false) ? trimmedNow : nil)
            if wasEmpty != nowEmpty || (!wasEmpty && prevName != nil && nowName != nil && prevName != nowName) {
                changed.append(RestoreUnexpectedSlotChange(
                    slot: slot,
                    expected: wasEmpty ? "(empty)" : (prevName ?? "Preset \(slot)"),
                    actual: nowEmpty ? "(empty)" : (nowName ?? "Preset \(slot)")
                ))
            }
        }
        return changed
    }

    public static func formatReportText(_ report: RestoreRunResult) -> String {
        var lines: [String] = [
            "Nano Cortex Editor — Restore Report",
            "===================================",
            "Backup ID: \(report.backupId ?? "unknown")",
            "Mode: \(report.mode == .selected ? "Selected Presets Only" : "Full Restore")",
            "Status: \(report.phase.rawValue)",
            "Started: \(report.startedAt.isEmpty ? "—" : report.startedAt)",
            "Finished: \(report.finishedAt.isEmpty ? "—" : report.finishedAt)",
            "",
            "Summary:",
            "  Verified: \(report.counts.verified)",
            "  Verified with warnings: \(report.counts.verifiedWithWarnings)",
            "  Skipped: \(report.counts.skipped)",
            "  Already empty: \(report.counts.skippedAlreadyEmpty)",
            "  Mismatches: \(report.counts.mismatch)",
            "  Failed: \(report.counts.failed)",
        ]
        if !report.pendingSlots.isEmpty {
            lines.append("  Remaining (paused): \(report.pendingSlots.map(String.init).joined(separator: ", "))")
        }
        if let err = report.error, !err.isEmpty {
            lines.append("")
            lines.append("Error: \(err)")
        }
        if let w = report.originWarning, !w.isEmpty {
            lines.append("")
            lines.append("Origin warning: \(w)")
        }
        if let w = report.muteRestoreWarning, !w.isEmpty {
            lines.append("Mute warning: \(w)")
        }
        if let r = report.pauseReason, !r.isEmpty {
            lines.append("Pause reason: \(r)")
        }
        if !report.slotResults.isEmpty {
            lines.append("")
            lines.append("Shared Slots:")
            for sr in report.slotResults {
                let tail = sr.ok ? "OK" : "FAILED" + (sr.error.map { " — \($0)" } ?? "")
                lines.append("  \(sr.kind.rawValue) slot \(sr.slot) (“\(sr.name)”): \(tail)")
            }
        }
        if !report.footswitchResults.isEmpty {
            lines.append("")
            lines.append("Footswitches:")
            for fr in report.footswitchResults {
                let tail = fr.ok ? "OK" : "FAILED" + (fr.error.map { " — \($0)" } ?? "")
                lines.append("  \(fr.label) -> Preset \(fr.preset): \(tail)")
            }
        }
        lines.append("")
        lines.append("Preset Details:")
        for row in report.slotOutcomes {
            let s = row.outcome
            let namePart = s.name.map { " (“\($0)”)" } ?? ""
            lines.append("  Preset #\(row.number)\(namePart): \(s.status.rawValue)")
            for w in s.warnings { lines.append("    [warning] \(w)") }
            for d in s.diffs { lines.append("    [diff] \(d)") }
            if let err = s.error, !err.isEmpty { lines.append("    [error] \(err)") }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

// MARK: - RestoreEnvironment Protocol & Headless State Machine Runner

public struct RestoreListAndLibraryResult: Sendable {
    public var ok: Bool
    public var presetCount: Int
    public var captureSlotCount: Int
    public var cabSlotCount: Int
    public var emptyPresets: Set<Int>       // 1-based
    public var presetNames: [Int: String]   // 1-based
    public var listToken: Int
    public var error: String?

    public init(
        ok: Bool,
        presetCount: Int = 0,
        captureSlotCount: Int = 0,
        cabSlotCount: Int = 0,
        emptyPresets: Set<Int> = [],
        presetNames: [Int: String] = [:],
        listToken: Int = 0,
        error: String? = nil
    ) {
        self.ok = ok
        self.presetCount = presetCount
        self.captureSlotCount = captureSlotCount
        self.cabSlotCount = cabSlotCount
        self.emptyPresets = emptyPresets
        self.presetNames = presetNames
        self.listToken = listToken
        self.error = error
    }
}

public struct RestoreSwitchResult: Sendable {
    public var ok: Bool
    public var aborted: Bool
    public var sentSwitch: Bool
    public var pinnedGeneration: UInt64?
    public var code: String?
    public var error: String?

    public init(
        ok: Bool,
        aborted: Bool = false,
        sentSwitch: Bool = false,
        pinnedGeneration: UInt64? = nil,
        code: String? = nil,
        error: String? = nil
    ) {
        self.ok = ok
        self.aborted = aborted
        self.sentSwitch = sentSwitch
        self.pinnedGeneration = pinnedGeneration
        self.code = code
        self.error = error
    }
}

public struct RestoreDeleteEmptyResult: Sendable {
    public var ok: Bool
    public var verifiedEmpty: Bool
    public var aborted: Bool
    public var sentDelete: Bool
    public var error: String?

    public init(ok: Bool, verifiedEmpty: Bool = false, aborted: Bool = false, sentDelete: Bool = false, error: String? = nil) {
        self.ok = ok
        self.verifiedEmpty = verifiedEmpty
        self.aborted = aborted
        self.sentDelete = sentDelete
        self.error = error
    }
}

public struct RestoreApplyResult: Sendable {
    public var ok: Bool
    public var aborted: String?      // "disconnected" | "mute-lost" | "cancelled" | "preset-switched"
    public var failedSteps: [String]
    public var pinnedGeneration: UInt64?
    public var error: String?

    public init(ok: Bool, aborted: String? = nil, failedSteps: [String] = [], pinnedGeneration: UInt64? = nil, error: String? = nil) {
        self.ok = ok
        self.aborted = aborted
        self.failedSteps = failedSteps
        self.pinnedGeneration = pinnedGeneration
        self.error = error
    }
}

public struct RestoreSaveResult: Sendable {
    public var ok: Bool
    public var ambiguous: Bool
    public var aborted: Bool
    public var code: String?
    public var error: String?

    public init(ok: Bool, ambiguous: Bool = false, aborted: Bool = false, code: String? = nil, error: String? = nil) {
        self.ok = ok
        self.ambiguous = ambiguous
        self.aborted = aborted
        self.code = code
        self.error = error
    }
}

public struct RestoreReadBackResult: Sendable {
    public var ok: Bool
    public var aborted: Bool
    public var code: String?
    public var actual: RestoreActualPreset?
    public var error: String?

    public init(ok: Bool, aborted: Bool = false, code: String? = nil, actual: RestoreActualPreset? = nil, error: String? = nil) {
        self.ok = ok
        self.aborted = aborted
        self.code = code
        self.actual = actual
        self.error = error
    }
}

public struct RestoreOriginVerifyResult: Sendable {
    public var ok: Bool
    public var empty: Bool
    public var reason: String

    public init(ok: Bool, empty: Bool = false, reason: String = "") {
        self.ok = ok
        self.empty = empty
        self.reason = reason
    }
}

public struct RestoreJournalIOError: Sendable {
    public var ok: Bool
    public var conflict: Bool
    public var error: String?

    public init(ok: Bool, conflict: Bool = false, error: String? = nil) {
        self.ok = ok
        self.conflict = conflict
        self.error = error
    }
}

public protocol RestoreEnvironment: Sendable {
    func preflightInput(isResume: Bool) async -> RestorePreflightInput
    func isStillConnected() async -> Bool
    func isListStillValid(token: Int) async -> Bool
    func isMuteConfirmedOn() async -> Bool
    func markMuteConfirmedOn(_ on: Bool) async
    func isDirty() async -> Bool
    func currentPresetNumber() async -> Int
    func currentPresetGeneration() async -> UInt64?
    func externalPresetChangeDetected() async -> Bool
    func externalDirtyEditDetected() async -> Bool
    func isPresetEmpty(_ number: Int) async -> Bool
    func presetName(_ number: Int) async -> String?
    func captureSlotName(_ slot: Int) async -> String?
    func footswitchPreset(_ label: String) async -> Int?
    func fwAtLeast23() async -> Bool
    func buildPedalSnapshot() async -> RestorePedalSnapshot

    func stopAudition() async -> Bool
    func readFreshListAndLibrary(timeout: TimeInterval) async -> RestoreListAndLibraryResult
    func readFreshMuteOutput(timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult
    func setAndConfirmMuteOutput(
        _ on: Bool,
        timeout: TimeInterval,
        retries: Int,
        expectedPresetForUnmute: Int?,
        guardBeforeWrite: (@Sendable () async -> String?)?
    ) async -> BackupMuteReadResult

    func loadAndSettlePreset(
        _ number: Int,
        timeout: TimeInterval,
        retries: Int,
        originRestore: Bool,
        canSwitch: @Sendable () async -> String?
    ) async -> RestoreSwitchResult

    func verifyFreshOriginState(_ originPreset: Int, timeout: TimeInterval) async -> RestoreOriginVerifyResult
    func deleteAndVerifyEmptyPreset(_ number: Int, timeout: TimeInterval) async -> RestoreDeleteEmptyResult
    func applyPresetPlan(slotNum: Int, plan: PresetImportPlan, applyCabMic: Bool, applyExpression: Bool, expectedGeneration: UInt64?) async -> RestoreApplyResult
    func savePresetSlot(_ number: Int, name: String, timeout: TimeInterval, expectedGeneration: UInt64?) async -> RestoreSaveResult
    func reloadAndReadBackPreset(
        _ number: Int,
        timeout: TimeInterval,
        expectCabTone: Bool,
        expectOnFxSlots: [Slot],
        readExpression: Bool,
        canSwitch: @Sendable () async -> String?
    ) async -> RestoreReadBackResult

    func restoreCaptureSlot(slot: Int, name: String, hash: String?) async -> RestoreSharedSlotResult
    func restoreCabSlot(slot: Int, name: String, isFactory: Bool, mic: String?, position: Int?) async -> RestoreSharedSlotResult
    func assignFootswitch(label: String, presetNumber: Int) async -> RestoreFootswitchResult

    func writeRestoreJournal(backupId: String, runToken: String, journal: RestoreJournal, create: Bool) async -> RestoreJournalIOError
    func clearRestoreJournal(backupId: String, runToken: String) async -> RestoreJournalIOError
}

public extension RestoreEnvironment {
    func externalDirtyEditDetected() async -> Bool { false }
}

public enum RestoreRunner {
    public static func run(
        validatedBackup: RestoreValidatedBackup,
        env: any RestoreEnvironment,
        options: RestoreOptions = RestoreOptions(),
        resumeJournal: RestoreJournal? = nil,
        checker: NanoPresetChecker = .shared,
        timing: RestoreTiming = RestoreTiming(),
        clock: @Sendable () -> Date = { Date() },
        isCancelRequested: @escaping @Sendable () -> Bool = { false },
        isUnmuteAborted: @escaping @Sendable () -> Bool = { false },
        onState: (@Sendable (RestorePhase) async -> Void)? = nil,
        onProgress: (@Sendable (RestoreProgress) async -> Void)? = nil
    ) async -> RestoreRunResult {
        func emitState(_ p: RestorePhase) async { await onState?(p) }
        func emitProgress(_ p: RestoreProgress) async { await onProgress?(p) }
        func isoNow() -> String { BackupManifestValidator.formatISO8601(clock()) }

        let backupId = validatedBackup.backupId
        let backupSha256 = validatedBackup.backupSha256
        let backup = validatedBackup.backup
        let startedAt = resumeJournal?.startedAt ?? isoNow()

        await emitState(.precheck)

        // 1. Resume journal strict validation (defense-in-depth before touching pedal!)
        if let rj = resumeJournal {
            if rj.backupId != backupId || rj.backupSha256 != backupSha256 {
                await emitState(.failed)
                return RestoreRunResult(
                    ok: false,
                    phase: .failed,
                    code: "journal_backup_mismatch",
                    error: "Cannot resume: the backup on disk does not match the restore journal’s verified SHA-256 digest.",
                    backupId: backupId,
                    runToken: rj.runToken,
                    mode: rj.mode,
                    startedAt: startedAt,
                    finishedAt: isoNow(),
                    switchedAny: rj.switchedAny
                )
            }
            if let invalidReason = RestoreJournalValidator.validate(rj, expectedBackupId: backupId) {
                await emitState(.failed)
                return RestoreRunResult(
                    ok: false,
                    phase: .failed,
                    code: "journal_invalid",
                    error: "Cannot resume: \(invalidReason)",
                    backupId: backupId,
                    runToken: rj.runToken,
                    mode: rj.mode,
                    startedAt: startedAt,
                    finishedAt: isoNow(),
                    switchedAny: rj.switchedAny
                )
            }
        }

        // 2. Pre-flight check
        let pf = RestorePlan.checkPreflight(await env.preflightInput(isResume: resumeJournal != nil))
        if !pf.ok {
            await emitState(.failed)
            return RestoreRunResult(
                ok: false,
                phase: .failed,
                code: pf.code?.rawValue ?? "preflight_failed",
                error: pf.message ?? "Cannot start restore right now.",
                backupId: backupId,
                runToken: resumeJournal?.runToken,
                mode: resumeJournal?.mode ?? options.mode,
                startedAt: startedAt,
                finishedAt: isoNow(),
                switchedAny: resumeJournal?.switchedAny ?? false
            )
        }

        // Stop active audition before reading or mutating
        let stoppedAud = await env.stopAudition()
        let stillConnAfterAud = await env.isStillConnected()
        if !stoppedAud || !stillConnAfterAud {
            await emitState(.failed)
            return RestoreRunResult(
                ok: false,
                phase: .failed,
                code: "audition_stop_failed",
                error: "Could not stop the active audition before restoring. Nothing was changed.",
                backupId: backupId,
                runToken: resumeJournal?.runToken,
                mode: resumeJournal?.mode ?? options.mode,
                startedAt: startedAt,
                finishedAt: isoNow(),
                switchedAny: resumeJournal?.switchedAny ?? false
            )
        }

        // 3. Re-read fresh 64-preset list and pedal library first (mandatory on both fresh & resume!)
        await emitProgress(RestoreProgress(
            phase: .precheck,
            done: 0,
            total: 1,
            message: "Reading current 64-preset list and library from pedal…",
            muteStatus: "Mute Guitar Output: reading…"
        ))
        let listRes = await env.readFreshListAndLibrary(timeout: timing.listTimeoutSeconds)
        guard await env.isStillConnected(), listRes.ok else {
            await emitState(.failed)
            return RestoreRunResult(
                ok: false,
                phase: .failed,
                code: "list_read_failed",
                error: listRes.error ?? "Could not read the current 64-preset list and library from the pedal. Nothing was changed.",
                backupId: backupId,
                runToken: resumeJournal?.runToken,
                mode: resumeJournal?.mode ?? options.mode,
                startedAt: startedAt,
                finishedAt: isoNow(),
                switchedAny: resumeJournal?.switchedAny ?? false
            )
        }
        guard listRes.presetCount == 64, listRes.captureSlotCount >= 25, listRes.cabSlotCount >= 5 else {
            await emitState(.failed)
            return RestoreRunResult(
                ok: false,
                phase: .failed,
                code: "list_incomplete",
                error: "The pedal returned an incomplete list (\(listRes.presetCount) presets, \(listRes.captureSlotCount) capture slots, \(listRes.cabSlotCount) cab slots). Nothing was changed.",
                backupId: backupId,
                runToken: resumeJournal?.runToken,
                mode: resumeJournal?.mode ?? options.mode,
                startedAt: startedAt,
                finishedAt: isoNow(),
                switchedAny: resumeJournal?.switchedAny ?? false
            )
        }
        // Re-check dirty / cancel after metadata refresh await!
        if await env.isDirty() {
            await emitState(.failed)
            return RestoreRunResult(
                ok: false,
                phase: .failed,
                code: "dirty",
                error: "Unsaved edits appeared on the pedal while reading the preset list. Save or discard edits first; nothing was changed.",
                backupId: backupId,
                runToken: resumeJournal?.runToken,
                mode: resumeJournal?.mode ?? options.mode,
                startedAt: startedAt,
                finishedAt: isoNow(),
                switchedAny: resumeJournal?.switchedAny ?? false
            )
        }

        // On resume: detect unexpected pedal changes on remaining slots
        if let rj = resumeJournal, !options.allowUnexpectedChanges {
            let changed = RestorePlan.detectUnexpectedPedalChanges(
                journal: rj,
                currentPresetNames: listRes.presetNames,
                currentEmptySet: listRes.emptyPresets
            )
            if !changed.isEmpty {
                await emitState(.failed)
                return RestoreRunResult(
                    ok: false,
                    phase: .failed,
                    code: "unexpected_pedal_change",
                    error: "The pedal changed unexpectedly while restore was paused (\(changed.map { "Preset \($0.slot)" }.joined(separator: ", "))).",
                    backupId: backupId,
                    runToken: rj.runToken,
                    mode: rj.mode,
                    startedAt: startedAt,
                    finishedAt: isoNow(),
                    unexpectedChanges: changed,
                    switchedAny: rj.switchedAny
                )
            }
        }

        // Build preset map and target slots
        var backupByNum: [Int: JSONValue] = [:]
        for e in backup["presets"]?.arrayValue ?? [] {
            if let n = e["number"]?.intValue, (1...64).contains(n) {
                backupByNum[n] = e
            }
        }

        let mode = resumeJournal?.mode ?? options.mode
        let restoreSlots = resumeJournal?.restoreSlots ?? options.restoreSlots
        let restoreFootswitches = resumeJournal?.restoreFootswitches ?? options.restoreFootswitches
        let applyExpression = resumeJournal?.applyExpression ?? options.applyExpression
        let ensureEmptyCleared = resumeJournal?.ensureEmptyCleared ?? options.ensureEmptyCleared
        let missingCaptureChoices = resumeJournal?.missingCaptureChoices ?? options.missingCaptureChoices
        let missingCabChoices = resumeJournal?.missingCabChoices ?? options.missingCabChoices

        let targetSlots: [Int]
        if let rj = resumeJournal {
            targetSlots = rj.targetSlots
        } else if mode == .selected {
            targetSlots = Array(Set(options.selectedSlots.filter { (1...64).contains($0) && backupByNum[$0] != nil })).sorted()
        } else {
            targetSlots = backupByNum.keys.sorted()
        }
        guard !targetSlots.isEmpty else {
            await emitState(.failed)
            return RestoreRunResult(
                ok: false,
                phase: .failed,
                code: "no_slots",
                error: "No presets selected to restore.",
                backupId: backupId,
                mode: mode,
                startedAt: startedAt,
                finishedAt: isoNow()
            )
        }

        let runToken = resumeJournal?.runToken ?? RestoreJournalValidator.generateRunToken()
        let originPreset = resumeJournal?.originPreset ?? pf.originPreset
        let originPresetWasEmpty = resumeJournal?.originPresetWasEmpty ?? listRes.emptyPresets.contains(originPreset)
        let originPresetName: String? = resumeJournal?.originPresetName ?? (originPresetWasEmpty ? nil : listRes.presetNames[originPreset])

        var completedSlots = resumeJournal?.completedSlots ?? [:]
        var pendingSlots = resumeJournal?.pendingSlots ?? targetSlots.filter { completedSlots[String($0)] == nil }
        var slotsDone = resumeJournal?.slotsDone ?? !restoreSlots
        var footswitchesDone = resumeJournal?.footswitchesDone ?? !restoreFootswitches
        var switchedAny = resumeJournal?.switchedAny ?? false
        // Preserve failed shared slot & footswitch writes across resume!
        var slotResults = resumeJournal?.slotResults ?? []
        var footswitchResults = resumeJournal?.footswitchResults ?? []
        let listToken = listRes.listToken

        var lastExpectedNames: [String: String?] = [:]
        var lastExpectedEmpty: [Int] = []
        func snapshotExpectedList() async -> ([String: String?], [Int]) {
            guard await env.isStillConnected() else { return (lastExpectedNames, lastExpectedEmpty) }
            var names: [String: String?] = [:]
            var empty: [Int] = []
            for i in 1...64 {
                if await env.isPresetEmpty(i) {
                    empty.append(i)
                    names[String(i)] = nil
                } else {
                    names[String(i)] = await env.presetName(i)
                }
            }
            lastExpectedNames = names
            lastExpectedEmpty = empty
            return (names, empty)
        }
        _ = await snapshotExpectedList()

        // 4. FRESH Mute read BEFORE persisting originalMuteOutput or touching Mute!
        // originalMuteOutput starts as nil until fresh read confirms exact 0 or 1.
        final class RunnerFlags: @unchecked Sendable {
            private let lock = NSLock()
            private var _muteConfirmedOn = false
            private var _paused = false
            var muteConfirmedOn: Bool {
                get { lock.withLock { _muteConfirmedOn } }
                set { lock.withLock { _muteConfirmedOn = newValue } }
            }
            var paused: Bool {
                get { lock.withLock { _paused } }
                set { lock.withLock { _paused = newValue } }
            }
        }
        let runnerFlags = RunnerFlags()

        var originalMuteOutput: Bool? = resumeJournal?.originalMuteOutput
        var muteWasForcedOn = resumeJournal?.muteWasForcedOn ?? false

        await emitProgress(RestoreProgress(
            phase: .precheck,
            done: completedSlots.count,
            total: targetSlots.count,
            message: "Reading current Mute Guitar Output state from pedal…",
            muteStatus: "Mute Guitar Output: reading…"
        ))
        let freshMute = await env.readFreshMuteOutput(timeout: timing.muteTimeoutSeconds, retries: 1)
        guard await env.isStillConnected(),
              freshMute.ok,
              freshMute.fresh,
              let rawMute = freshMute.reportedRaw,
              (rawMute == 0 || rawMute == 1) else {
            await emitState(.failed)
            return RestoreRunResult(
                ok: false,
                phase: .failed,
                code: "mute_unreadable",
                error: freshMute.error ?? "Could not freshly confirm Mute Guitar Output (exact 0 or 1) from the pedal. Nothing was written or switched.",
                backupId: backupId,
                runToken: runToken,
                mode: mode,
                startedAt: startedAt,
                finishedAt: isoNow(),
                switchedAny: switchedAny
            )
        }

        let currentMuteIsOn = (rawMute == 1)
        if resumeJournal == nil {
            originalMuteOutput = currentMuteIsOn
            muteWasForcedOn = !currentMuteIsOn
        }

        func makeJournal(
            status: RestoreJournalStatus = .inProgress,
            currentSlot: Int? = nil,
            muteRestored: Bool = false,
            reason: String = "Restore in progress."
        ) async -> RestoreJournal {
            let (expNames, expEmpty) = await snapshotExpectedList()
            return RestoreJournal(
                backupId: backupId,
                runToken: runToken,
                backupSha256: backupSha256,
                status: status,
                mode: mode,
                startedAt: startedAt,
                updatedAt: isoNow(),
                originPreset: originPreset,
                originPresetWasEmpty: originPresetWasEmpty,
                originPresetName: originPresetName,
                originalMuteOutput: originalMuteOutput,
                muteConfirmed: runnerFlags.muteConfirmedOn,
                muteWasForcedOn: muteWasForcedOn,
                muteRestored: muteRestored,
                switchedAny: switchedAny,
                restoreSlots: restoreSlots,
                slotsDone: slotsDone,
                restoreFootswitches: restoreFootswitches,
                footswitchesDone: footswitchesDone,
                applyExpression: applyExpression,
                ensureEmptyCleared: ensureEmptyCleared,
                missingCaptureChoices: missingCaptureChoices,
                missingCabChoices: missingCabChoices,
                targetSlots: targetSlots,
                pendingSlots: pendingSlots,
                currentSlot: currentSlot,
                completedSlots: completedSlots,
                expectedPresetNames: expNames,
                expectedEmptySlots: expEmpty,
                slotResults: slotResults,
                footswitchResults: footswitchResults,
                reason: reason
            )
        }

        // Persist initial restore-journal.json BEFORE sending Mute ON or writing anything!
        let initJournal = await makeJournal(
            status: .inProgress,
            currentSlot: nil,
            muteRestored: false,
            reason: "Restore starting — confirming Mute Guitar Output ON."
        )
        let initWrite = await env.writeRestoreJournal(
            backupId: backupId,
            runToken: runToken,
            journal: initJournal,
            create: resumeJournal == nil
        )
        if !initWrite.ok {
            await emitState(.failed)
            return RestoreRunResult(
                ok: false,
                phase: .failed,
                code: initWrite.conflict ? "journal_conflict" : "journal_write_failed",
                error: "Could not persist restore journal before starting: \(initWrite.error ?? "unknown error"). Nothing was written or switched.",
                backupId: backupId,
                runToken: runToken,
                mode: mode,
                startedAt: startedAt,
                finishedAt: isoNow(),
                switchedAny: switchedAny
            )
        }

        // 5. MUTE_OUTPUT — ALWAYS confirm exact fresh type 66 field 16 === 1 before switching/writing!
        await emitState(.muteOutput)
        if currentMuteIsOn {
            runnerFlags.muteConfirmedOn = true
            await env.markMuteConfirmedOn(true)
            let stillOn = await env.isMuteConfirmedOn()
            let connNow = await env.isStillConnected()
            if !stillOn || !connNow || isCancelRequested() || isUnmuteAborted() {
                runnerFlags.muteConfirmedOn = false
                var errMsg = isUnmuteAborted()
                    ? "Restore aborted because Mute Guitar Output unmute was attempted."
                    : isCancelRequested()
                    ? "Restore cancelled before writing to the pedal."
                    : "Mute Guitar Output left confirmed ON before restore could begin. Nothing was written or switched."
                let failJournal = await makeJournal(status: .muteUnrestored, reason: errMsg)
                let jWr = await env.writeRestoreJournal(backupId: backupId, runToken: runToken, journal: failJournal, create: false)
                if !jWr.ok {
                    errMsg += " Also failed to update restore-journal.json: \(jWr.error ?? "storage error")."
                }
                await emitState(.failed)
                return RestoreRunResult(
                    ok: false,
                    phase: .failed,
                    code: jWr.ok ? "mute_unconfirmed" : "journal_write_failed",
                    error: errMsg,
                    backupId: backupId,
                    runToken: runToken,
                    mode: mode,
                    startedAt: startedAt,
                    finishedAt: isoNow(),
                    switchedAny: switchedAny,
                    originPreset: originPreset,
                    originalMuteOutput: originalMuteOutput,
                    muteConfirmedOn: false,
                    muteWasForcedOn: muteWasForcedOn
                )
            }
        } else {
            await emitProgress(RestoreProgress(
                phase: .muteOutput,
                done: completedSlots.count,
                total: targetSlots.count,
                message: "Turning Mute Guitar Output ON and confirming…",
                muteStatus: "Mute Guitar Output: confirming ON…"
            ))
            let muteRes = await env.setAndConfirmMuteOutput(
                true,
                timeout: timing.muteTimeoutSeconds,
                retries: 1,
                expectedPresetForUnmute: nil,
                guardBeforeWrite: {
                    if isUnmuteAborted() { return "Restore aborted because Mute Guitar Output unmute was attempted." }
                    if isCancelRequested() { return "Restore cancelled before muting output." }
                    if !(await env.isStillConnected()) { return "Pedal disconnected before muting output." }
                    if await env.isDirty() { return "Unsaved edits appeared before muting output." }
                    return nil
                }
            )
            if !muteRes.confirmed || !BackupPlan.isFreshExactMute(muteRes, wantOn: true) {
                var errMsg = muteRes.error ?? "Could not confirm Mute Guitar Output ON (type 66 field 16 === 1). Nothing was written or switched."
                let stillConn = await env.isStillConnected()
                // Use `isFreshConfirmedOff` (NOT `isFreshExactMute` which requires `ok == true`!).
                let freshConfirmedOff = stillConn && BackupPlan.isFreshConfirmedOff(muteRes)
                var clearedOnFail = false
                var failCode = "mute_unconfirmed"
                if freshConfirmedOff && resumeJournal == nil {
                    let clr = await env.clearRestoreJournal(backupId: backupId, runToken: runToken)
                    if clr.ok {
                        clearedOnFail = true
                    } else {
                        failCode = "journal_clear_failed"
                        errMsg += " Also failed to clear restore-journal.json: \(clr.error ?? "storage error")."
                    }
                } else {
                    muteWasForcedOn = true
                    let failJournal = await makeJournal(status: .muteUnrestored, reason: errMsg)
                    let jWr = await env.writeRestoreJournal(backupId: backupId, runToken: runToken, journal: failJournal, create: false)
                    if !jWr.ok {
                        failCode = "journal_write_failed"
                        errMsg += " Also failed to update restore-journal.json: \(jWr.error ?? "storage error")."
                    }
                }
                await emitState(.failed)
                return RestoreRunResult(
                    ok: false,
                    phase: .failed,
                    code: failCode,
                    error: errMsg,
                    backupId: backupId,
                    runToken: runToken,
                    mode: mode,
                    startedAt: startedAt,
                    finishedAt: isoNow(),
                    switchedAny: switchedAny,
                    originPreset: originPreset,
                    originalMuteOutput: originalMuteOutput,
                    muteConfirmedOn: false,
                    muteWasForcedOn: muteWasForcedOn,
                    journalCleared: clearedOnFail
                )
            }
            runnerFlags.muteConfirmedOn = true
            muteWasForcedOn = true
            await env.markMuteConfirmedOn(true)
        }

        // Dynamic live mute check — clears muteConfirmedOn immediately if OFF or invalid report arrived!
        @Sendable func isLiveMuteConfirmedOn() async -> Bool {
            guard runnerFlags.muteConfirmedOn else { return false }
            if !(await env.isMuteConfirmedOn()) {
                runnerFlags.muteConfirmedOn = false
                return false
            }
            return true
        }

        @Sendable func canKeepGoing() async -> String? {
            if isUnmuteAborted() { return "unmute_aborted" }
            if isCancelRequested() { return "cancelled" }
            if !(await env.isStillConnected()) { return "disconnected" }
            if !(await isLiveMuteConfirmedOn()) { return "mute_lost" }
            if await env.externalPresetChangeDetected() { return "preset_changed_on_device" }
            if await env.externalDirtyEditDetected() { return "dirty" }
            if !(await env.isListStillValid(token: listToken)) { return "list_changed" }
            return nil
        }

        var lastExpectedActivePreset = await env.currentPresetNumber()
        if lastExpectedActivePreset <= 0 { lastExpectedActivePreset = originPreset }

        var pauseState: String? = nil
        var pauseReason: String? = nil
        var journalWriteError: String? = nil
        let totalSlots = targetSlots.count

        // Propagate ALL journal write errors — fail closed immediately!
        func persistChecked(
            status: RestoreJournalStatus = .inProgress,
            currentSlot: Int? = nil,
            muteRestored: Bool = false,
            reason: String = "Restore in progress."
        ) async -> Bool {
            let j = await makeJournal(status: status, currentSlot: currentSlot, muteRestored: muteRestored, reason: reason)
            let wr = await env.writeRestoreJournal(backupId: backupId, runToken: runToken, journal: j, create: false)
            if !wr.ok {
                let err = wr.error ?? "Could not persist restore-journal.json."
                journalWriteError = err
                if pauseState == nil {
                    pauseState = "storage_error"
                    pauseReason = err
                }
                return false
            }
            return true
        }

        let postMutePersisted = await persistChecked(reason: "Mute Guitar Output confirmed ON.")

        // 6. OPTIONAL RESTORE_SLOTS (OFF by default — persists slotResults across resume!)
        if pauseState == nil && postMutePersisted && restoreSlots && !slotsDone {
            await emitState(.restoreSlots)
            for cs in backup["pedal"]?["captureSlots"]?.arrayValue ?? [] {
                if let why = await canKeepGoing() { pauseState = why; break }
                guard let slot = cs["slot"]?.intValue, (1...25).contains(slot),
                      let name = cs["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
                let curName = await env.captureSlotName(slot)
                if RestorePlan.sameName(curName, name) { continue }
                if await env.isDirty() {
                    pauseState = "dirty"
                    pauseReason = "Preset became dirty before restoring capture slot \(slot)."
                    break
                }
                await emitProgress(RestoreProgress(
                    phase: .restoreSlots,
                    done: completedSlots.count,
                    total: totalSlots,
                    message: "Restoring capture slot \(slot) (“\(name)”)…",
                    muteStatus: "Mute Guitar Output: ON (confirmed)"
                ))
                let res = await env.restoreCaptureSlot(slot: slot, name: name, hash: RestorePlan.normalizeHash(cs["hash"]?.stringValue))
                slotResults.append(res)
                if !(await persistChecked(reason: "Updated capture slot \(slot).")) { break }
                if let why = await canKeepGoing() { pauseState = why; break }
            }

            if pauseState == nil {
                for bs in backup["pedal"]?["cabSlots"]?.arrayValue ?? [] {
                    if let why = await canKeepGoing() { pauseState = why; break }
                    guard let slot = bs["slot"]?.intValue, (1...5).contains(slot),
                          let name = bs["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
                    if await env.isDirty() {
                        pauseState = "dirty"
                        pauseReason = "Preset became dirty before restoring cab slot \(slot)."
                        break
                    }
                    await emitProgress(RestoreProgress(
                        phase: .restoreSlots,
                        done: completedSlots.count,
                        total: totalSlots,
                        message: "Restoring cab slot \(slot) (“\(name)”)…",
                        muteStatus: "Mute Guitar Output: ON (confirmed)"
                    ))
                    let isFactory = bs["source"]?.stringValue == "factory"
                    let res = await env.restoreCabSlot(
                        slot: slot,
                        name: name,
                        isFactory: isFactory,
                        mic: isFactory ? bs["mic"]?.stringValue : nil,
                        position: isFactory ? bs["position"]?.intValue : nil
                    )
                    slotResults.append(res)
                    if !(await persistChecked(reason: "Updated cab slot \(slot).")) { break }
                    if let why = await canKeepGoing() { pauseState = why; break }
                }
            }
            if pauseState == nil {
                slotsDone = true
                _ = await persistChecked(reason: "Finished restoring shared slots.")
            }
        }

        // 7. RESTORE_PRESETS
        if pauseState == nil {
            await emitState(.restorePresets)
            while let slotNum = pendingSlots.first {
                if let why = await canKeepGoing() { pauseState = why; break }

                guard let entry = backupByNum[slotNum] else {
                    completedSlots[String(slotNum)] = RestoreSlotOutcome(
                        status: .skipped,
                        warnings: ["Backup entry for Preset \(slotNum) is missing; skipped."]
                    )
                    pendingSlots.removeFirst()
                    if !(await persistChecked(currentSlot: nil)) { break }
                    continue
                }
                let entryStatus = entry["status"]?.stringValue ?? ""
                if entryStatus == "failed" || (entryStatus != "empty" && (entry["preset"] == nil || entry["preset"] == .null)) {
                    completedSlots[String(slotNum)] = RestoreSlotOutcome(
                        status: .skipped,
                        warnings: ["Backup entry for Preset \(slotNum) had status “\(entryStatus)”; skipped."]
                    )
                    pendingSlots.removeFirst()
                    if !(await persistChecked(currentSlot: nil)) { break }
                    continue
                }

                // Guard against dirty state before switching/operating on a new slot!
                let curPresetBefore = await env.currentPresetNumber()
                if await env.isDirty(), curPresetBefore != slotNum {
                    pauseState = "dirty"
                    pauseReason = "Refused to switch away from dirty Preset \(curPresetBefore) before restoring Preset \(slotNum)."
                    break
                }

                if !(await persistChecked(currentSlot: slotNum, reason: "Restoring Preset \(slotNum)…")) { break }

                // CASE A: backup status == "empty"
                if entryStatus == "empty" {
                    if await env.isPresetEmpty(slotNum) {
                        completedSlots[String(slotNum)] = RestoreSlotOutcome(status: .skippedAlreadyEmpty)
                        pendingSlots.removeFirst()
                        if !(await persistChecked(currentSlot: nil)) { break }
                        await emitProgress(RestoreProgress(
                            phase: .restorePresets,
                            done: completedSlots.count,
                            total: totalSlots,
                            currentPreset: slotNum,
                            message: "Preset \(slotNum) already empty.",
                            muteStatus: "Mute Guitar Output: ON (confirmed)"
                        ))
                        continue
                    }
                    if !ensureEmptyCleared {
                        completedSlots[String(slotNum)] = RestoreSlotOutcome(
                            status: .skipped,
                            warnings: ["Empty-slot clearing was turned off."]
                        )
                        pendingSlots.removeFirst()
                        if !(await persistChecked(currentSlot: nil)) { break }
                        continue
                    }
                    if await env.isDirty() {
                        pauseState = "dirty"
                        pauseReason = "Cannot delete Preset \(slotNum) while unsaved edits are present."
                        break
                    }
                    await emitProgress(RestoreProgress(
                        phase: .restorePresets,
                        done: completedSlots.count,
                        total: totalSlots,
                        currentPreset: slotNum,
                        message: "Clearing empty Preset \(slotNum)…",
                        muteStatus: "Mute Guitar Output: ON (confirmed)"
                    ))
                    let deletingActiveSlot = (slotNum == curPresetBefore)
                    let delRes = await env.deleteAndVerifyEmptyPreset(slotNum, timeout: timing.listTimeoutSeconds)
                    // Only mark switchedAny if deleting the ACTIVE slot actually went out (deleting an inactive slot does NOT switch presets!)
                    if deletingActiveSlot && (delRes.sentDelete || delRes.ok) {
                        switchedAny = true
                        let afterDel = await env.currentPresetNumber()
                        if afterDel > 0 { lastExpectedActivePreset = afterDel }
                    }
                    if let why = await canKeepGoing() { pauseState = why; break }
                    if delRes.aborted {
                        pauseState = "cancelled"
                        pauseReason = delRes.error ?? "Delete of Preset \(slotNum) was aborted."
                        break
                    }
                    if delRes.ok && delRes.verifiedEmpty {
                        completedSlots[String(slotNum)] = RestoreSlotOutcome(status: .verified, name: "(empty)")
                    } else {
                        completedSlots[String(slotNum)] = RestoreSlotOutcome(
                            status: .failed,
                            name: "(empty)",
                            error: delRes.error ?? "Preset \(slotNum) could not be confirmed empty after delete."
                        )
                    }
                    pendingSlots.removeFirst()
                    if !(await persistChecked(currentSlot: nil)) { break }
                    continue
                }

                // CASE B: backup status == "ok" | "partial"
                guard let targetPreset = entry["preset"] else {
                    completedSlots[String(slotNum)] = RestoreSlotOutcome(status: .skipped, warnings: ["Missing preset body for Preset \(slotNum)."])
                    pendingSlots.removeFirst()
                    if !(await persistChecked(currentSlot: nil)) { break }
                    continue
                }
                let presetName = targetPreset["name"]?.stringValue ?? "Preset \(slotNum)"
                let capKey = (targetPreset["capture"]?["on"]?.boolValue == true) ? RestorePlan.captureKey(for: targetPreset["capture"]) : ""
                let cabKey = (targetPreset["cab"]?["on"]?.boolValue == true) ? RestorePlan.cabKey(for: targetPreset["cab"]) : ""
                let capChoice = capKey.isEmpty ? .keep : (missingCaptureChoices[capKey] ?? .keep)
                let cabChoice = cabKey.isEmpty ? .keep : (missingCabChoices[cabKey] ?? .keep)

                // Check whether user opted to SKIP presets with missing capture/cab
                let wrappedDoc = wrapSinglePresetForPlanner(targetPreset, backupOrigin: backup["origin"])
                let snap0 = await env.buildPedalSnapshot()
                let importOpts = PresetImportOptions(
                    missingCapture: capChoice == .disable ? .bypass : .keep,
                    missingCab: cabChoice == .disable ? .bypass : .keep,
                    applyExpression: applyExpression
                )
                let checked0 = PresetFormatCheckResult(ok: true, kind: .preset, data: wrappedDoc, errors: [], warnings: [])
                guard case .valid(let plan0) = PresetImportPlanner.plan(checked: checked0, environment: snap0.toImportEnvironment(), options: importOpts, effects: checker.effects) else {
                    completedSlots[String(slotNum)] = RestoreSlotOutcome(
                        status: .failed,
                        name: presetName,
                        error: "Could not build apply plan for Preset \(slotNum)."
                    )
                    pendingSlots.removeFirst()
                    if !(await persistChecked(currentSlot: nil)) { break }
                    continue
                }

                if case .missing(let missingName, _, _, _) = plan0.capture, capChoice == .skip {
                    completedSlots[String(slotNum)] = RestoreSlotOutcome(
                        status: .skipped,
                        name: presetName,
                        warnings: ["Skipped: missing capture “\(missingName)”."]
                    )
                    pendingSlots.removeFirst()
                    if !(await persistChecked(currentSlot: nil)) { break }
                    await emitProgress(RestoreProgress(
                        phase: .restorePresets,
                        done: completedSlots.count,
                        total: totalSlots,
                        currentPreset: slotNum,
                        presetName: presetName,
                        message: "Skipped Preset \(slotNum) (missing capture).",
                        muteStatus: "Mute Guitar Output: ON (confirmed)"
                    ))
                    continue
                }
                if case .missing(let missingName, _, _) = plan0.cab, cabChoice == .skip {
                    completedSlots[String(slotNum)] = RestoreSlotOutcome(
                        status: .skipped,
                        name: presetName,
                        warnings: ["Skipped: missing cab / IR “\(missingName)”."]
                    )
                    pendingSlots.removeFirst()
                    if !(await persistChecked(currentSlot: nil)) { break }
                    await emitProgress(RestoreProgress(
                        phase: .restorePresets,
                        done: completedSlots.count,
                        total: totalSlots,
                        currentPreset: slotNum,
                        presetName: presetName,
                        message: "Skipped Preset \(slotNum) (missing cab / IR).",
                        muteStatus: "Mute Guitar Output: ON (confirmed)"
                    ))
                    continue
                }

                var finalOutcome: RestoreSlotOutcome? = nil
                for attempt in 0..<2 {
                    if let why = await canKeepGoing() { pauseState = why; break }
                    if attempt > 0 {
                        // Guard EVERY retry on live confirmed Mute ON + !dirty + !cancelled!
                        let muteOk = await isLiveMuteConfirmedOn()
                        let dirtyNow = await env.isDirty()
                        if !muteOk || dirtyNow {
                            pauseState = dirtyNow ? "dirty" : "mute_lost"
                            pauseReason = "Aborted retry of Preset \(slotNum) because pedal state was dirty or Mute ON was not confirmed."
                            break
                        }
                    }

                    await emitProgress(RestoreProgress(
                        phase: .restorePresets,
                        done: completedSlots.count,
                        total: totalSlots,
                        currentPreset: slotNum,
                        presetName: presetName,
                        message: "\(attempt == 0 ? "Restoring" : "Retrying") Preset \(slotNum) · “\(presetName)” (\(completedSlots.count + 1) of \(totalSlots))…",
                        muteStatus: "Mute Guitar Output: ON (confirmed)"
                    ))

                    // 1. Load target slot (guarding switch AND retry on live Mute ON + !dirty + !cancelled!)
                    let curNow = await env.currentPresetNumber()
                    var pinnedGen: UInt64? = nil
                    if curNow != slotNum {
                        let muteOk = await isLiveMuteConfirmedOn()
                        let dirtyNow = await env.isDirty()
                        if !muteOk || dirtyNow {
                            pauseState = dirtyNow ? "dirty" : "mute_lost"
                            pauseReason = "Refused to switch to Preset \(slotNum) while dirty or unmuted."
                            break
                        }
                        let ld = await env.loadAndSettlePreset(
                            slotNum,
                            timeout: timing.presetTimeoutSeconds,
                            retries: 1,
                            originRestore: false,
                            canSwitch: {
                                if let why = await canKeepGoing() { return why }
                                if await env.isDirty() { return "dirty" }
                                return nil
                            }
                        )
                        // Set switchedAny ONLY when a preset switch was actually transmitted (never on pre-send abort!)
                        if ld.sentSwitch || ld.ok {
                            switchedAny = true
                            lastExpectedActivePreset = slotNum
                        }
                        pinnedGen = ld.pinnedGeneration
                        if let why = await canKeepGoing() { pauseState = why; break }
                        if ld.aborted {
                            pauseState = ld.code ?? "cancelled"
                            pauseReason = ld.error ?? "Switch to Preset \(slotNum) aborted."
                            break
                        }
                        if !ld.ok {
                            finalOutcome = RestoreSlotOutcome(
                                status: .failed,
                                name: presetName,
                                error: ld.error ?? "Could not load Preset \(slotNum)."
                            )
                            break
                        }
                    } else {
                        // Already on slotNum — do NOT falsely mark switchedAny!
                        pinnedGen = await env.currentPresetGeneration()
                    }

                    // 2. Plan & apply via shared PresetImportPlan (ZERO type-137 reads for bypassed FX!)
                    let snap = await env.buildPedalSnapshot()
                    guard case .valid(let plan) = PresetImportPlanner.plan(checked: checked0, environment: snap.toImportEnvironment(), options: importOpts, effects: checker.effects) else {
                        finalOutcome = RestoreSlotOutcome(status: .failed, name: presetName, error: "Could not plan Preset \(slotNum).")
                        break
                    }
                    let applyRes = await env.applyPresetPlan(
                        slotNum: slotNum,
                        plan: plan,
                        applyCabMic: restoreSlots,
                        applyExpression: applyExpression,
                        expectedGeneration: pinnedGen
                    )
                    if let why = await canKeepGoing() { pauseState = why; break }
                    if !applyRes.ok {
                        if applyRes.aborted == "disconnected" { pauseState = "disconnected"; break }
                        if applyRes.aborted == "mute-lost" || applyRes.aborted == "cancelled" || applyRes.aborted == "preset-switched" || applyRes.aborted == "dirty" || applyRes.aborted == "event-fence-timeout" {
                            pauseState = applyRes.aborted == "mute-lost" ? "mute_lost"
                                : (applyRes.aborted == "preset-switched" ? "preset_changed_on_device"
                                : (applyRes.aborted == "dirty" ? "dirty"
                                : (applyRes.aborted == "event-fence-timeout" ? "event_fence_timeout" : "cancelled")))
                            pauseReason = applyRes.error ?? "Apply stopped."
                            break
                        }
                        finalOutcome = RestoreSlotOutcome(
                            status: .failed,
                            name: presetName,
                            diffs: applyRes.failedSteps.map { "Failed write: \($0)" },
                            error: applyRes.error ?? "Failed to apply settings to Preset \(slotNum)."
                        )
                        break
                    }
                    // NEVER call Save (type 3) when ANY required apply step failed!
                    if !applyRes.failedSteps.isEmpty {
                        finalOutcome = RestoreSlotOutcome(
                            status: .failed,
                            name: presetName,
                            diffs: applyRes.failedSteps.map { "Failed write: \($0)" },
                            error: "Apply had \(applyRes.failedSteps.count) failed step\(applyRes.failedSteps.count == 1 ? "" : "s"); skipped Save (type 3) to avoid committing a partial preset."
                        )
                        break
                    }

                    // 3. Save preset slot with backup name (passing the PINNED generation — never re-sampled in Save!)
                    let saveGen = applyRes.pinnedGeneration ?? pinnedGen
                    let saveRes = await env.savePresetSlot(slotNum, name: presetName, timeout: timing.listTimeoutSeconds, expectedGeneration: saveGen)
                    if let why = await canKeepGoing() { pauseState = why; pauseReason = saveRes.error; break }
                    if saveRes.aborted {
                        pauseState = saveRes.code ?? "dirty"
                        pauseReason = saveRes.error ?? "Save of Preset \(slotNum) paused to preserve edits."
                        break
                    }
                    if !saveRes.ok {
                        finalOutcome = RestoreSlotOutcome(
                            status: .failed,
                            name: presetName,
                            error: saveRes.error ?? "Could not confirm saving Preset \(slotNum)."
                        )
                        break
                    }

                    // 4. Reload & read back preset from flash, then compare with exact tolerances
                    let expectOnFxSlots: [Slot] = Slot.allCases.filter { s in
                        if case .apply(let model, true, false, _, _)? = plan.effects[s], !model.params.isEmpty {
                            return true
                        }
                        return false
                    }
                    let expectCabTone: Bool = {
                        if case .selectSlot = plan.cab { return true }
                        return false
                    }()
                    let rb = await env.reloadAndReadBackPreset(
                        slotNum,
                        timeout: timing.presetTimeoutSeconds,
                        expectCabTone: expectCabTone,
                        expectOnFxSlots: expectOnFxSlots,
                        readExpression: applyExpression && plan.expression != nil,
                        canSwitch: {
                            if let why = await canKeepGoing() { return why }
                            if await env.isDirty() { return "dirty" }
                            return nil
                        }
                    )
                    if let why = await canKeepGoing() { pauseState = why; break }
                    if rb.aborted {
                        pauseState = rb.code ?? "cancelled"
                        pauseReason = rb.error ?? "Reload of Preset \(slotNum) aborted."
                        break
                    }
                    guard rb.ok, let actual = rb.actual else {
                        finalOutcome = RestoreSlotOutcome(
                            status: .mismatch,
                            name: presetName,
                            diffs: [rb.error ?? "Could not read back Preset \(slotNum) after saving."],
                            retries: attempt
                        )
                        if attempt == 0 { continue }
                        break
                    }

                    let cmp = RestorePlan.compareRestoredPreset(
                        expectedPreset: targetPreset,
                        plan: plan,
                        applyCabMic: restoreSlots,
                        applyExpression: applyExpression,
                        actual: actual,
                        fwAtLeast23: await env.fwAtLeast23()
                    )
                    finalOutcome = RestoreSlotOutcome(
                        status: cmp.status,
                        name: presetName,
                        warnings: cmp.warnings,
                        diffs: cmp.diffs,
                        retries: attempt
                    )
                    if cmp.status != .mismatch { break }
                }

                if pauseState != nil { break }
                completedSlots[String(slotNum)] = finalOutcome ?? RestoreSlotOutcome(status: .failed, name: presetName, error: "Unknown restore error.")
                pendingSlots.removeFirst()
                if !(await persistChecked(currentSlot: nil)) { break }
                await emitProgress(RestoreProgress(
                    phase: .restorePresets,
                    done: completedSlots.count,
                    total: totalSlots,
                    currentPreset: slotNum,
                    presetName: presetName,
                    message: "Restored \(completedSlots.count) of \(totalSlots) presets…",
                    muteStatus: "Mute Guitar Output: ON (confirmed)"
                ))
            }
        }

        // 8. OPTIONAL RESTORE_FOOTSWITCHES
        if pauseState == nil && restoreFootswitches && !footswitchesDone {
            await emitState(.restoreFootswitches)
            let bkFs = backup["pedal"]?["footswitches"]
            for label in ["IA", "IB", "IIA", "IIB"] {
                if let why = await canKeepGoing() { pauseState = why; break }
                guard let want = bkFs?[label]?.intValue, (1...64).contains(want) else { continue }
                if await env.footswitchPreset(label) == want { continue }
                if await env.isDirty() {
                    pauseState = "dirty"
                    pauseReason = "Preset dirty before footswitch \(label) restore."
                    break
                }
                await emitProgress(RestoreProgress(
                    phase: .restoreFootswitches,
                    done: completedSlots.count,
                    total: totalSlots,
                    message: "Assigning footswitch \(label) to Preset \(want)…",
                    muteStatus: "Mute Guitar Output: ON (confirmed)"
                ))
                let res = await env.assignFootswitch(label: label, presetNumber: want)
                footswitchResults.append(res)
                if !(await persistChecked(reason: "Updated footswitch \(label).")) { break }
                if let why = await canKeepGoing() { pauseState = why; break }
            }
            if pauseState == nil {
                footswitchesDone = true
                _ = await persistChecked(reason: "Finished restoring footswitches.")
            }
        }

        // 9. RESTORE_ORIGIN_AND_MUTE (FAIL-CLOSED CLEANUP!)
        await emitState(.restoreOriginAndMute)
        var originVerified = false
        var originSkippedEmpty = false
        var originWarning: String? = nil
        var muteRestored = !muteWasForcedOn
        var muteRestoreWarning: String? = nil
        var journalCleared = false

        let paused = (pauseState != nil)
        runnerFlags.paused = paused

        @Sendable func cleanupStillAllowed() async -> Bool {
            guard !runnerFlags.paused,
                  !isCancelRequested(),
                  !isUnmuteAborted() else { return false }
            let conn = await env.isStillConnected()
            guard conn else { return false }
            if await env.externalPresetChangeDetected() { return false }
            let muteOn = await isLiveMuteConfirmedOn()
            guard muteOn else { return false }
            let dirtyNow = await env.isDirty()
            return !dirtyNow
        }

        func verifyOriginUnanimous() async -> RestoreOriginVerifyResult {
            guard await cleanupStillAllowed() else { return RestoreOriginVerifyResult(ok: false, reason: "state_changed") }
            let vr = await env.verifyFreshOriginState(originPreset, timeout: timing.presetTimeoutSeconds)
            guard vr.ok else { return vr }
            let allowed = await cleanupStillAllowed()
            let cur = await env.currentPresetNumber()
            let stillOk = allowed && (cur == originPreset)
            return RestoreOriginVerifyResult(ok: stillOk, empty: vr.empty, reason: stillOk ? "" : "state_changed")
        }

        let connForCleanup = await env.isStillConnected()
        let muteForCleanup = await isLiveMuteConfirmedOn()
        let externalChanged = await env.externalPresetChangeDetected()
        if !paused && connForCleanup && muteForCleanup && !isCancelRequested() && !isUnmuteAborted() {
            let dirtyNow = await env.isDirty()
            let originEmptyNow = await env.isPresetEmpty(originPreset)
            let curAfter = await env.currentPresetNumber()
            let unexpectedExternalJump = externalChanged || (curAfter > 0 && curAfter != lastExpectedActivePreset)

            if dirtyNow {
                originVerified = false
                originWarning = "Origin preset could not be restored because unsaved edits remain on the pedal; Mute Guitar Output was kept ON for safety."
            } else if unexpectedExternalJump {
                // Fail closed on external preset change (e.g., hardware footswitch) — NEVER overwrite user selection!
                originVerified = false
                originWarning = "Active preset changed externally during restore (now Preset \(curAfter > 0 ? String(curAfter) : "?")); did not overwrite it and kept Mute Guitar Output ON for safety."
            } else if !switchedAny {
                let vr = await verifyOriginUnanimous()
                if vr.ok {
                    originVerified = true
                } else {
                    if vr.empty { originSkippedEmpty = true }
                    originVerified = false
                    originWarning = "Could not freshly confirm origin Preset \(originPreset) (\(vr.reason.isEmpty ? "origin_changed" : vr.reason)); Mute Guitar Output was kept ON for safety."
                }
            } else if originEmptyNow {
                originSkippedEmpty = true
                originVerified = false
                originWarning = "Origin Preset \(originPreset) is empty or was deleted during restore, so it was not reloaded. Mute Guitar Output was kept ON for safety — select a preset and check Mute before playing."
            } else if curAfter == originPreset {
                let vr = await verifyOriginUnanimous()
                if vr.ok {
                    originVerified = true
                } else {
                    if vr.empty { originSkippedEmpty = true }
                    originVerified = false
                    originWarning = "Could not freshly confirm origin Preset \(originPreset) (\(vr.reason.isEmpty ? "state_unconfirmed" : vr.reason)); Mute Guitar Output was kept ON for safety."
                }
            } else {
                await emitProgress(RestoreProgress(
                    phase: .restoreOriginAndMute,
                    done: completedSlots.count,
                    total: totalSlots,
                    currentPreset: originPreset,
                    message: "Returning to origin Preset \(originPreset)…",
                    muteStatus: "Mute Guitar Output: verifying origin & restoring…"
                ))
                let backRes = await env.loadAndSettlePreset(
                    originPreset,
                    timeout: timing.presetTimeoutSeconds,
                    retries: 1,
                    originRestore: true,
                    canSwitch: { (await cleanupStillAllowed()) ? nil : "cleanup_blocked" }
                )
                let stillAllowed = await cleanupStillAllowed()
                if backRes.ok && stillAllowed {
                    let vr = await verifyOriginUnanimous()
                    if vr.ok {
                        originVerified = true
                    } else {
                        if vr.empty { originSkippedEmpty = true }
                        originVerified = false
                        originWarning = "Could not freshly confirm return to origin Preset \(originPreset) (\(vr.reason.isEmpty ? "state_unconfirmed" : vr.reason)); Mute Guitar Output was kept ON for safety."
                    }
                } else {
                    originVerified = false
                    originWarning = "Could not confirm return to origin Preset \(originPreset) (state_unconfirmed); Mute Guitar Output was kept ON for safety." + (["refused", "dirty", "state_unconfirmed"].contains(backRes.code) ? backRes.error.map { " " + $0 } ?? "" : "")
                }
            }

            // Capture verified origin generation right after unanimous verification so any later generation bump
            // blocks final automatic Mute OFF even if active preset returned to origin!
            let verifiedOriginGen: UInt64? = originVerified ? await env.currentPresetGeneration() : nil

            // Restore originalMuteOutput ONLY when originVerified AND originalMuteOutput is a known Bool,
            // rechecking cancel, dirty, external preset change, live Mute ON, origin, AND pinned generation before EVERY OFF attempt/retry!
            @Sendable func canUnmuteGuard() async -> String? {
                if isCancelRequested() { return "Restore was cancelled before restoring Mute OFF." }
                if isUnmuteAborted() { return "Restore was aborted before restoring Mute OFF." }
                if !(await env.isStillConnected()) { return "Pedal disconnected before restoring Mute OFF." }
                if await env.externalPresetChangeDetected() { return "Active preset changed externally before restoring Mute OFF." }
                if !(await isLiveMuteConfirmedOn()) { return "Mute Guitar Output left confirmed ON before restoring Mute OFF." }
                if await env.isDirty() { return "Unsaved edits appeared before restoring Mute OFF." }
                if await env.currentPresetNumber() != originPreset { return "Active preset changed away from origin before restoring Mute OFF." }
                if let pinnedGen = verifiedOriginGen, await env.currentPresetGeneration() != pinnedGen {
                    return "Preset generation changed before restoring Mute OFF."
                }
                if await env.isPresetEmpty(originPreset) { return "Origin preset became empty before restoring Mute OFF." }
                return nil
            }

            let unmuteGuardErr = await canUnmuteGuard()
            if originVerified, let origMute = originalMuteOutput, unmuteGuardErr == nil {
                if muteWasForcedOn && origMute == false {
                    await emitProgress(RestoreProgress(
                        phase: .restoreOriginAndMute,
                        done: completedSlots.count,
                        total: totalSlots,
                        message: "Restoring Mute Guitar Output to OFF…",
                        muteStatus: "Mute Guitar Output: restoring OFF…"
                    ))
                    let unmuteRes = await env.setAndConfirmMuteOutput(
                        false,
                        timeout: timing.muteTimeoutSeconds,
                        retries: 1,
                        expectedPresetForUnmute: originPreset,
                        guardBeforeWrite: canUnmuteGuard
                    )
                    if unmuteRes.confirmed && BackupPlan.isFreshExactMute(unmuteRes, wantOn: false) {
                        muteRestored = true
                    } else {
                        muteRestored = false
                        muteRestoreWarning = unmuteRes.error ?? "Restore finished, but Mute Guitar Output could not be confirmed OFF (type 66 field 16 === 0). Check/restore Mute before playing."
                    }
                } else {
                    muteRestored = true
                }
            } else if muteWasForcedOn {
                muteRestored = false
                if originWarning == nil && originalMuteOutput == nil {
                    muteRestoreWarning = "Original Mute Guitar Output state was unknown; Mute was kept ON for safety."
                } else if muteRestoreWarning == nil {
                    muteRestoreWarning = originWarning ?? unmuteGuardErr
                }
            }
        } else if muteWasForcedOn {
            muteRestored = false
        }

        // 10. Journal disposition: clear ONLY when fully finished & mute confirmed restored & no journal error!
        // Propagate ALL journal clear errors — NEVER report DONE if journal clear fails!
        var journalClearError: String? = nil
        if !paused && journalWriteError == nil && pendingSlots.isEmpty && originVerified && muteRestored {
            let clr = await env.clearRestoreJournal(backupId: backupId, runToken: runToken)
            if clr.ok {
                journalCleared = true
            } else {
                journalCleared = false
                journalClearError = clr.error ?? "Restore finished, but could not clear restore-journal.json."
            }
        } else {
            let jStatus: RestoreJournalStatus
            if pauseState == "disconnected" {
                jStatus = .pausedDisconnected
            } else if pauseState == "cancelled" || pauseState == "unmute_aborted" {
                jStatus = .pausedCancelled
            } else {
                jStatus = .muteUnrestored
            }
            let jReason: String
            switch pauseState {
            case "unmute_aborted":
                jReason = "Restore aborted immediately because Mute Guitar Output unmute was attempted in Settings."
            case "mute_lost":
                jReason = "Restore aborted because Mute Guitar Output was reported OFF or invalid during restore."
            case "cancelled":
                jReason = "Restore paused by user cancel."
            case "disconnected":
                jReason = "Restore paused because the pedal disconnected."
            default:
                jReason = pauseReason ?? originWarning ?? muteRestoreWarning ?? "Restore paused or Mute Guitar Output not yet restored."
            }
            let finalJ = await makeJournal(
                status: jStatus,
                currentSlot: pendingSlots.first,
                muteRestored: muteRestored,
                reason: jReason
            )
            let finalPersist = await env.writeRestoreJournal(backupId: backupId, runToken: runToken, journal: finalJ, create: false)
            if !finalPersist.ok && journalWriteError == nil {
                journalWriteError = finalPersist.error ?? "Could not persist final restore-journal.json."
            }
        }

        // 11. Tally final report
        var counts = RestoreSummaryCounts()
        let rows: [RestoreSlotOutcomeRow] = completedSlots
            .compactMap { k, v in Int(k).map { RestoreSlotOutcomeRow(number: $0, outcome: v) } }
            .sorted { $0.number < $1.number }
        for row in rows {
            switch row.outcome.status {
            case .verified: counts.verified += 1
            case .verifiedWithWarnings: counts.verifiedWithWarnings += 1
            case .skipped: counts.skipped += 1
            case .skippedAlreadyEmpty: counts.skippedAlreadyEmpty += 1
            case .mismatch: counts.mismatch += 1
            case .failed: counts.failed += 1
            }
        }
        let sharedFailed = slotResults.contains { !$0.ok } || footswitchResults.contains { !$0.ok }
        let anyJournalErr = journalWriteError ?? journalClearError

        let finalPhase: RestorePhase
        if pauseState == "disconnected" {
            finalPhase = .pausedDisconnected
        } else if pauseState == "cancelled" || pauseState == "unmute_aborted" {
            finalPhase = .pausedCancelled
        } else if pauseState != nil || journalWriteError != nil {
            finalPhase = .failed
        } else if counts.mismatch > 0 || counts.failed > 0 || sharedFailed || !originVerified || !muteRestored || journalClearError != nil {
            finalPhase = .partial
        } else {
            finalPhase = .done
        }

        await emitState(finalPhase)
        return RestoreRunResult(
            ok: finalPhase == .done,
            phase: finalPhase,
            code: journalWriteError != nil ? "journal_write_failed" : (journalClearError != nil ? "journal_clear_failed" : nil),
            error: anyJournalErr,
            backupId: backupId,
            runToken: runToken,
            mode: mode,
            startedAt: startedAt,
            finishedAt: isoNow(),
            totalSlots: totalSlots,
            completedCount: rows.count,
            pendingSlots: pendingSlots,
            counts: counts,
            slotOutcomes: rows,
            slotResults: slotResults,
            footswitchResults: footswitchResults,
            switchedAny: switchedAny,
            originPreset: originPreset,
            originVerified: originVerified,
            originSkippedEmpty: originSkippedEmpty,
            originWarning: originWarning,
            originalMuteOutput: originalMuteOutput,
            muteConfirmedOn: runnerFlags.muteConfirmedOn,
            muteWasForcedOn: muteWasForcedOn,
            muteRestored: muteRestored,
            muteRestoreWarning: muteRestoreWarning,
            pauseState: pauseState,
            pauseReason: pauseReason,
            journalCleared: journalCleared
        )
    }

    private static func wrapSinglePresetForPlanner(_ presetObj: JSONValue, backupOrigin: JSONValue?) -> JSONValue {
        let origin = backupOrigin ?? .object(["app": .string("Nano Cortex Editor"), "exportedAt": .string("2026-01-01T00:00:00Z")])
        return .object([
            "format": .string("nano-preset"),
            "formatVersion": .string(NanoPresetChecker.version),
            "origin": origin,
            "preset": presetObj,
        ])
    }
}
