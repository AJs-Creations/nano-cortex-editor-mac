// Metadata the pedal sends on connect (the "FE stream" reply to the metadata
// request `06 C0 08 03 01 00 00 00`): field 17 capture slots (25), 18 presets
// (64), 19 IR slots (5). And the library reply (type 77): field 3 factory
// captures, 4 factory IRs, 5 user captures, 6 user IRs.

import Foundation

public struct Metadata: Equatable, Sendable {
    public var presetNames: [String]      // 64 entries, "" where empty or unreadable
    /// The presets (from 0) the pedal itself lists as empty. Only these count as free, never one without a readable name or
    /// one that is called "Empty" (DECISIONS #58). It says nothing about the sound such a preset loads.
    public var emptyPresets: Set<Int>
    public var captureNames: [String]     // ≥ 25 entries
    public var irNames: [String]          // ≥ 5 entries

    /// nil unless the lists are all there: 64 presets, 25 capture slots and 5 IR slots. `parse` fills up what is missing with
    /// empty names, and a preset that looks empty is offered to save over.
    public static func complete(_ body: [UInt8]) -> Metadata? {
        let top = ProtoFields.parse(body)
        return top[17].count >= 25 && top[18].count >= 64 && top[19].count >= 5 ? parse(body) : nil
    }
    /// Whether an answer of type 2 carries the lists, not just the state.
    static func hasLists(_ body: [UInt8]) -> Bool { let top = ProtoFields.parse(body); return [17, 18, 19].contains { !top[$0].isEmpty } }

    /// The list entry of an empty preset, whole: no name, and an author of two empty texts (PROTOCOL-NOTES §7).
    public static let emptyPresetEntry: [UInt8] = [0x0A, 0x00, 0x22, 0x04, 0x0A, 0x00, 0x12, 0x00]

    /// Authoritative empty preset entry byte comparison (never classify emptiness by preset name `"Empty"`).
    public static func isEmptyPresetEntryBytes(_ bytes: [UInt8]) -> Bool {
        bytes == emptyPresetEntry
    }

    /// The position in a list is the number of the preset or slot, so an entry that can't be read keeps its place, without a name.
    public static func parse(_ body: [UInt8]) -> Metadata {
        let top = ProtoFields.parse(body)
        // At least 25 capture / 5 IR / 64 preset entries; the pedal may list more (firmware 2.2.1 reports capture slot 26 and cab slot 6 in use).
        func pad(_ a: [String], _ n: Int) -> [String] { var x = a; while x.count < n { x.append("") }; return x }
        func names(_ list: Int, _ field: Int) -> [String] { top[list].map { $0.bytes.flatMap { ProtoFields.parse($0).string(field) } ?? "" } }
        let presets = names(18, 1).map { $0.count > 120 ? "" : $0 }
        return Metadata(presetNames: pad(presets, 64), emptyPresets: Set(top[18].indices.filter { top[18][$0].bytes == emptyPresetEntry }),
                        captureNames: pad(names(17, 2), 25), irNames: pad(names(19, 1), 5))
    }
}

public struct LibraryCapture: Equatable, Sendable {
    public var index: Int          // position in its list; the pedal addresses items by it
    public var hash: String
    public var name: String
    public var type: String
    public var tags: [String]
    public var instrument: String
    public var author: String
    public var description: String
    public var corrupted: Bool
}

public struct LibraryItem: Equatable, Sendable { public var index: Int; public var name: String }

public struct Library: Equatable, Sendable {
    public var factoryCaptures: [LibraryCapture]
    public var userCaptures: [LibraryCapture]
    public var factoryIRs: [LibraryItem]
    public var userIRs: [LibraryItem]

    /// Record: 1 hash, 2 name, 4 { 2: author }, 5 description, 6 type, 7 tags, 10 instrument, 13 corrupted.
    public static func parse(_ body: [UInt8]) -> Library {
        let f = ProtoFields.parse(body)
        func captures(_ n: Int) -> [LibraryCapture] {
            f[n].compactMap(\.bytes).enumerated().map { i, raw in
                let r = ProtoFields.parse(raw)
                return LibraryCapture(index: i, hash: r.string(1) ?? "", name: r.string(2) ?? "", type: r.string(6) ?? "default",
                                      tags: r[7].compactMap(\.string), instrument: r.string(10) ?? "",
                                      author: r.message(4)?.string(2) ?? "", description: CaptureText.description(r.string(5)),
                                      corrupted: (r.int(13) ?? 0) != 0)
            }.filter { !$0.name.isEmpty && !$0.corrupted }
        }
        func items(_ n: Int) -> [LibraryItem] { f[n].compactMap(\.string).enumerated().map { LibraryItem(index: $0, name: $1) }.filter { !$0.name.isEmpty } }
        return Library(factoryCaptures: captures(3), userCaptures: captures(5), factoryIRs: items(4), userIRs: items(6))
    }
}
