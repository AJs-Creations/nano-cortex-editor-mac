// Known message types (the u32 trailing a frame). Numbers come from the DrD85
// editor, the pedal recordings and the phone-app trace; see docs/PROTOCOL-NOTES.md.

import Foundation
import CryptoKit

public enum MessageType: UInt32, Sendable, CaseIterable {
    case stateRequest = 1
    case captureDetails = 17, captureDetailsReply = 18
    case savePresetReply = 4
    case uploadCapture = 13
    case uploadCaptureReply = 14
    case setPresetSlots = 29
    case setPresetSlotsReply = 30
    case deviceInfoRequest = 46
    case deviceInfoReply = 47
    case retrieveExpAssignments = 60, retrieveExpAssignmentsReply = 61, saveExpAssignments = 62, saveExpAssignmentsReply = 63
    case expressionNotice = 64   // `{1:1 3:2}` between 60 and 61; `{5:1}`/`{3:1 5:1}` in capture mode; meaning unknown
    case retrieveSettings = 65, retrieveSettingsReply = 66, saveSettings = 67, saveSettingsReply = 68
    case retrieveLibraryContent = 76, retrieveLibraryContentReply = 77
    case setCabinetSlotContent = 78, setCabinetSlotContentReply = 79
    case setCaptureSlotContent = 80, setCaptureSlotContentReply = 81
    case keepAlive = 91, keepAliveReply = 92
    case renamePreset = 111, renamePresetReply = 112
    case presetDirtyStateChanged = 115
    case tunerMode = 127
    case tunerMetering = 128
    case tempo = 145
}

/// Capture metadata text, cleaned the same way wherever it is shown, searched or sent (the Electron edition's
/// `pro/capture-text.js`).
public enum CaptureText {
    /// What is shown and searched. A capture without a description comes back from the pedal as the literal text
    /// "null" (seen on a real pedal, 2026-10-23), and some captures carry their Cortex Cloud product ID as the whole
    /// description (seen 2026-10-24). Empty, blank, "null" (any case) and a bare ID all become ""; real text is kept as
    /// is. The Info popover offers "Open in Cortex Cloud" for the ID (`cloudId`).
    public static func description(_ text: String?) -> String {
        let t = stored(text)
        return cloudId(t) == nil ? t : ""
    }

    /// What a capture record keeps and writes to the pedal: "" for empty, blank and "null" (never written); anything
    /// else as it came, a bare Cortex Cloud ID included, so a capture sent from Cortex Cloud carries the same
    /// description as before and the pedal keeps the link (DECISIONS #35).
    public static func stored(_ text: String?) -> String {
        guard let text else { return "" }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty || t.lowercased() == "null" ? "" : text
    }

    /// The Cortex Cloud product ID when the whole trimmed description is exactly one UUID (8-4-4-4-12 hex digits,
    /// any case), lowercased; nil for anything else (an ID inside a sentence included).
    public static func cloudId(_ text: String?) -> String? {
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let u = Array(t.utf8)
        guard u.count == 36 else { return nil }
        for (i, c) in u.enumerated() {
            if [8, 13, 18, 23].contains(i) { guard c == UInt8(ascii: "-") else { return nil }; continue }
            let digit = c >= UInt8(ascii: "0") && c <= UInt8(ascii: "9"), lower = c | 0x20
            guard digit || (lower >= UInt8(ascii: "a") && lower <= UInt8(ascii: "f")) else { return nil }
        }
        return t.lowercased()
    }

    /// The capture's page on Cortex Cloud (the Cloud tab loads it); nil unless `id` is a Cloud ID.
    public static func cloudURL(_ id: String) -> URL? {
        guard let id = cloudId(id) else { return nil }
        return URL(string: "https://cloud.neuraldsp.com/cloud/neural-capture/view/" + id)
    }
}

/// Metadata the pedal stores with a capture (the bundle's .json from Cortex Cloud).
public struct CaptureRecord: Equatable, Sendable {
    public var hash: String
    public var name: String
    public var cloudUUID: String
    public var authorId: String
    public var authorName: String
    public var description: String
    public var deviceType: String
    public var tags: [String]
    public var gainType: UInt64?
    public var instrumentType: String
    public var version: String

    public init(hash: String, name: String, cloudUUID: String, authorId: String = "", authorName: String = "", description: String = "",
                deviceType: String = "default", tags: [String] = [], gainType: UInt64? = nil, instrumentType: String = "instrument_not_set", version: String = "1") {
        self.hash = hash; self.name = name; self.cloudUUID = cloudUUID; self.authorId = authorId; self.authorName = authorName
        self.description = description; self.deviceType = deviceType; self.tags = tags; self.gainType = gainType
        self.instrumentType = instrumentType; self.version = version
    }

    /// Record layout: 1 hash, 2 name, 3 cloudUUID, 4 { 1 authorId, 2 authorName }, 5 description,
    /// 6 deviceType, 7 tags (repeated), 8 gainType, 10 instrumentType, 12 version.
    public func encode() -> [UInt8] {
        var w = ProtoWriter().string(1, hash).string(2, name).string(3, cloudUUID)
            .message(4, ProtoWriter().string(1, authorId).string(2, authorName))
            .string(5, CaptureText.stored(description)).string(6, deviceType)   // never "null"; a bare Cloud ID as it came
        for t in tags { w = w.string(7, t) }
        if let g = gainType { w = w.int(8, g) }
        return w.string(10, instrumentType).string(12, version).build()
    }

    public static func decode(_ f: ProtoFields) -> CaptureRecord {
        let author = f.message(4)
        return CaptureRecord(hash: f.string(1) ?? "", name: f.string(2) ?? "", cloudUUID: f.string(3) ?? "",
                             authorId: author?.string(1) ?? "", authorName: author?.string(2) ?? "",
                             description: CaptureText.stored(f.string(5)), deviceType: f.string(6) ?? "default",
                             tags: f[7].compactMap(\.string), gainType: f.int(8),
                             instrumentType: f.string(10) ?? "instrument_not_set", version: f.string(12) ?? "1")
    }
}

public enum Messages {
    /// Type 13: `{ 1: 6, 3: { 1: cns, 2: hex MD5 of cns }, 4: CaptureRecord }`, streamed.
    /// The MD5 is what the official app sends (DECISION #8 is about the framing; this is the payload).
    public static func uploadCapture(cns: [UInt8], record: CaptureRecord) -> [[UInt8]] {
        let digest = Insecure.MD5.hash(data: Data(cns)).map { String(format: "%02x", $0) }.joined()
        let body = ProtoWriter().int(1, 6).message(3, ProtoWriter().bytes(1, cns).string(2, digest)).bytes(4, record.encode()).build()
        return Frame.chunks(body: body, type: MessageType.uploadCapture.rawValue)
    }

    public struct UploadReply: Equatable, Sendable {
        public var ok: Bool; public var userIndex: Int; public var name: String; public var hash: String
    }
    /// Type 14: `{ 1: 6, 3: status, 4: { 1: userIndex, 2: name, 3: hash } }`.
    public static func parseUploadReply(body: [UInt8]) -> UploadReply {
        let f = ProtoFields.parse(body), rec = f.message(4)
        return UploadReply(ok: f.int(3) == 1, userIndex: Int(rec?.int(1) ?? 0), name: rec?.string(2) ?? "", hash: rec?.string(3) ?? "")
    }

    /// Type 29: preset change. Footswitch slots −1 = unchanged; field 9 is the footswitch slot holding the preset (0 IA, 1 IB),
    /// or 4: on none, or on IIA / IIB (`FootswitchSlot.presetChangeSlot`).
    public static func presetChange(index: Int, footswitchSlot: Int = 4) -> [UInt8] {
        let body = ProtoWriter().int(3, 0).int(4, UInt64(index)).int32(5, -1).int32(6, -1).int32(7, -1).int32(8, -1).int(9, UInt64(footswitchSlot)).build()
        return Frame.single(body: body, type: MessageType.setPresetSlots.rawValue)
    }
    /// Field 9 for a change to `index`, given the current footswitch assignments.
    public static func presetChange(index: Int, footswitch: Footswitches?) -> [UInt8] {
        presetChange(index: index, footswitchSlot: footswitch?.slot(holding: index)?.presetChangeSlot ?? FootswitchSlot.onNone)
    }
    /// Whether a type-30 answer accepts the change: field 4 is 1. A refusal leaves it out, `{1: 1}`.
    public static func presetChangeAccepted(_ body: [UInt8]) -> Bool { ProtoFields.parse(body).int(4) == 1 }
    /// Type 30 ack the app must send when the pedal reports a change (status = 1).
    public static let presetChangeAck: [UInt8] = Frame.single(body: ProtoWriter().int(4, 1).build(), type: MessageType.setPresetSlotsReply.rawValue)

    /// Type 111: `{ 1: UPDATE, 3: index, 4: name }`.
    public static func renamePreset(index: Int, name: String) -> [UInt8] {
        Frame.single(body: ProtoWriter().int(1, 1).int(3, UInt64(index)).string(4, name).build(), type: MessageType.renamePreset.rawValue)
    }

    /// Type 127: `{ 4: on, 5: baseFrequency f32, 6: liveTuner, 7: muted }`; off is `{ 4: 0 }`.
    public static func tunerMode(on: Bool, baseFrequency: Float = 440, live: Bool = true, muted: Bool = false) -> [UInt8] {
        let body = on ? ProtoWriter().int(4, 1).float32(5, baseFrequency).int(6, live ? 1 : 0).int(7, muted ? 1 : 0).build() : ProtoWriter().int(4, 0).build()
        return Frame.single(body: body, type: MessageType.tunerMode.rawValue)
    }
}
