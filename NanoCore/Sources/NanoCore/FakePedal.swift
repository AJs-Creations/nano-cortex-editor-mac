// A pedal that answers like the real one, through the same byte layouts, so the
// session, the UI and the tests run without hardware. Mirrors the Electron app's
// demo mode: replies go through the real parsers.

import Foundation
import CryptoKit

public struct DemoState: Sendable {
    public var presetNames: [String]
    public var captureNames: [String]
    public var irNames: [String]
    public var presetIndex = 1
    public var amp: [AmpKnob: Int] = [.gain: 127, .level: 127, .bass: 127, .mid: 127, .treble: 127]
    public var captureVolumeRaw = 127
    public var captureSlot = 2            // 1–25, 0 = bypassed
    public var cabSlot = 1                // 1–5, 0 = bypassed
    public var cabLevelDb = -10.0, cabHighPassHz = 20.0, cabLowPassHz = 20000.0
    public var cabMic = "Dynamic 57", cabPosition = 3
    public var gateOn = true, gateReduction = 50   // raw − 108, so outside 0…100 for a value we show as raw
    public var fxModel: [Slot: [UInt8]?] = [.pre1: Models.pre1.first { $0.name == "Green 808" }!.id, .pre2: nil, .post1: nil, .post2: Models.post2.first { $0.name == "Analog Delay" }!.id, .post3: Models.post3.first { $0.name == "Mind Hall" }!.id]
    public var fxOn: [Slot: Bool] = [.pre1: true, .pre2: false, .post1: false, .post2: true, .post3: true]
    public var fxParams: [Slot: [Float]] = [:]
    public var dirty = false
    public var tunerOn = false
    /// A4 in Hz as the last "tuner on" set it (state field 46); "tuner off" names none and leaves it.
    public var tunerReference: Float = 440
    public var libraryUser: [(name: String, hash: String)] = []
    public var firmware = "2.3.0"
    /// State field 25, eight hex characters. Not the pedal's id: it was another one on each of two firmware versions.
    public var deviceId: String?
    /// The stored gate amount when it is no whole 0–255 step (the pedal holds 0.1 and 0.3, for example); a turn of the knob replaces it.
    public var gateFraction: Float?
    /// What a preset without a capture and a cab still names, both bypassed: seen on one that had been saved to and deleted.
    public struct Leftover: Sendable, Equatable { public var capture: String, hash: String, cab: String, cabFull: String }
    public var leftover: Leftover?
    /// Whether the list entry of this empty preset names them too (fields 7–10, without the slots in 5 and 6), as right after
    /// a delete on firmware 2.3.0.
    public var leftoverInList = false
    /// List entries (field 18) to send as they are, by preset from 0: ones the editor can't read or doesn't know.
    public var presetEntries: [Int: [UInt8]] = [:]
    /// The footswitch the loaded preset was chosen with (state field 40; 4 = none).
    public var currentFootswitch = 4
    // Device page (PROTOCOL-NOTES §13): the values Anup's pedal reported at the start of the 2026-10-09 trace.
    public var deviceName = "Neural DSP Nano Cortex"
    public var serial = "NP00XXXXXX"
    public var ledBrightness = 153
    public var usbVolumeDb: Float = -6
    /// Monitoring (66 fields 15 / 16, written with 67 fields 12 / 13): global, not per preset.
    public var muteInput = false
    public var muteOutputs = false
    /// Test hook: emit this exact raw varint in type-66 field 16 instead of `muteOutputs ? 1 : 0` (e.g., `2` to test strict === 1 checks).
    public var muteOutputsRawOverride: UInt64? = nil
    /// Footswitch slots IA, IB, IIA, IIB (0-based preset indexes).
    public var footswitch = Footswitches(ia: 0, ib: 2, iia: 6, iib: 14)
    /// The current preset's tempo buffer (state field 56): a scope-0 write sets it, Save stores it in `presetTempos`.
    public var tempo = Tempo.defaultBPM
    /// What the pedal plays: scope-1 writes and the pedal's own tap change it without dirtying the preset.
    public var liveTempo = Tempo.defaultBPM
    /// Saved tempo per preset index (absent = 120); a preset change loads it.
    public var presetTempos: [Int: Double] = [:]
    /// NanOS 2.3+ (DECISIONS #41): the tempo screen is open after the first `3:1` that follows a close (that one only
    /// opens it). `tempoGlobal` is the pedal's Global | Preset mode (state field 55), `globalTempo` the tempo it plays
    /// in Global mode, `externalMidiClock` an external clock running (field 61: tempo writes are ignored). The
    /// metronome is what the last whole frame set (the pedal never reports it). Test hooks: `-demo.tempoGlobal YES`,
    /// `-demo.midiClock YES`, the dev remote's `/fakehooks?globaltempo=&midiclock=`.
    public var tempoScreenOpen = false
    public var tempoGlobal = false
    public var globalTempo = Tempo.defaultBPM
    public var externalMidiClock = false
    /// The metronome as the last `3:1` frame set it (every one replaces it; fields left out fall back to the protocol
    /// defaults, as on the real pedal). Starts muted, 0 dB, 4/4, 1/4, Blip.
    public var pedalMetronome = PedalMetronome()
    /// The firmware behaves like NanOS 2.3+ (the tempo screen); older keeps the 1.2.3 tempo frames.
    public var tempo23: Bool { Tempo23.applies(firmware: firmware) }
    /// Expression assignments per preset index (the demo's preset 2, index 1, has a full gain sweep).
    public var expression: [Int: ExpressionAssignments] = [1: ExpressionAssignments(ranges: [.gain: .init(min: 0, max: 255)])]
    /// The IR library (type 77 fields 4 and 6), apart from the slot names: Cloud IRs (15) join the user list and a
    /// delete (82) leaves it (DemoTransfers.swift). What plays as an audition, and a hook that refuses its stop.
    public var factoryIRs = ["412 V30", "412 Greenback", "412 Recto", "810 SVT", "212 Blue"]
    public var userIRs = ["OwnHammer 412 Mix"]
    public var auditioning: String?
    public var refuseAuditionStop = false
    /// The capture a Live Preview plays: the pedal's state dump names it (field 32) until the stop, as a real one did
    /// (2026-10-24: after a confirmed stop the app still showed the preview's capture until it read the state again).
    public var previewCapture: String? { auditioning.flatMap { $0.hasPrefix("capture: ") ? String($0.dropFirst(9)) : nil } }
    /// Capture slot 5's description is a bare Cortex Cloud product ID, like some real captures (made up, in capitals to
    /// show any case matches; the Electron demo's slot 5 has the same one), so its Info shows "Open in Cortex Cloud".
    public static let cloudIdSlot = 5
    public static let demoCloudId = "5D3E0C10-0D00-4A11-8C55-0000000000A5"

    /// A cab "slot" beyond the five: the preset plays it straight from the library.
    var cabName: String { cabSlot == 0 ? "" : cabSlot <= irNames.count ? irNames[cabSlot - 1] : "412 From The Library" }
    /// The same pedal on an empty preset, as a real one reports it: no capture, no cab, no effects, the gate off.
    public func emptied() -> DemoState {
        var s = self
        s.amp = [.gain: 127, .level: 127, .bass: 127, .mid: 127, .treble: 127]; s.captureVolumeRaw = 127
        s.captureSlot = 0; s.cabSlot = 0; s.leftover = nil; s.leftoverInList = false; s.cabLevelDb = 0; s.cabHighPassHz = 20; s.cabLowPassHz = 20000
        s.gateOn = false; s.gateReduction = 0; s.gateFraction = 0.3   // as a real one loaded (TRACE-2026-10-09 §2.5)
        // Every slot names an effect, the ones that are off too; which ones an empty preset names is not known.
        s.fxModel = [.pre1: [0x1B], .pre2: [0x1B], .post1: Varint.encode(7027), .post2: Varint.encode(6010), .post3: Varint.encode(8011)]; s.fxOn = [:]; s.fxParams = [:]
        s.tempo = Tempo.defaultBPM; s.dirty = false
        return s
    }

    public static func demo() -> DemoState {
        let presets = (1...64).map { i -> String in i <= 24 ? ["Princeton Clean", "JP2C Lead", "Jubilee Crunch", "5150 Rhythm", "VH4 Ambient Lead", "SVT Bass", "Tremolo Surf", "Funk Wah", "Fuzz Wall", "Octave Down Riff"][(i - 1) % 10] + (i > 10 ? " \((i - 1) / 10 + 1)" : "") : "" }
        let captures = ["Silver Jubilee Ch1", "5150 Lead", "JP2C Ch3", "Princeton 65", "VH4 Ch3", "SVT Classic", "Plexi 1959 Bright", "AC30 Top Boost", "Deluxe Reverb Vib", "Dumble ODS", "Recto Modern", "JCM800 2203", "Bassman 59", "Matchless DC30", "Friedman BE100", "Soldano SLO", "Orange OR50", "Two Rock Classic", "Bogner Ecstasy Blue", "Hiwatt DR103", "Trainwreck Express", "Fryette Deliverance", "EVH 5153 Red", "Darkglass B7K", "Tone King Imperial"]
        let irs = ["412 V30", "412 Greenback", "412 Recto", "810 SVT", "212 Blue"]
        var s = DemoState(presetNames: presets, captureNames: captures, irNames: irs)
        for i in 0..<24 { s.presetTempos[i] = [120, 96, 140, 110, 75, 100, 132, 105, 160, 90][i % 10] }
        s.tempo = s.presetTempos[s.presetIndex] ?? Tempo.defaultBPM; s.liveTempo = s.tempo
        return s
    }
}

/// Encodes the pedal's replies from a `DemoState` (also handy for tests).
public enum StateEncoder {
    /// The entry of one preset in the list (field 18), as two real lists have it (firmware 2.2.1 and 2.3.0): an empty one has
    /// an empty name and an empty author; a used one also its capture (5 slot from 0, 7 name, 8 whole hash) and its cab
    /// (6 slot from 1, 9 name, 10 name/mic/position), -1 for a slot when they play from the library. Without both, 5–10 are left out.
    static func presetEntry(_ name: String, _ s: DemoState) -> ProtoWriter {
        let author = name.isEmpty ? "" : "demo"
        var w = ProtoWriter().string(1, name).message(4, ProtoWriter().string(1, author).string(2, author))
        if name.isEmpty, s.leftoverInList, let old = s.leftover { return w.string(7, old.capture).string(8, old.hash).string(9, old.cab).string(10, old.cabFull) }
        if name.isEmpty || (s.captureSlot == 0 && s.cabSlot == 0) { return w }
        let capture = s.captureSlot > 0, cab = s.cabSlot > 0, none = UInt64(bitPattern: -1)
        w = w.int(5, capture ? UInt64(s.captureSlot - 1) : none).int(6, cab && s.cabSlot <= s.irNames.count ? UInt64(s.cabSlot) : none)
        let cabName = s.cabName
        return w.string(7, capture ? s.captureNames[s.captureSlot - 1] : "").string(8, capture ? demoHash(s.captureSlot - 1) : "").string(9, cabName).string(10, cab ? cabName + "/" + s.cabMic + "/\(s.cabPosition - 1)" : "")
    }
    /// `sounds`: what each preset holds, for its list entry; without them all have the live sound (the demo).
    public static func dump(_ s: DemoState, withLists: Bool, sounds: [DemoState] = []) -> [UInt8] {
        var w = ProtoWriter().int(1, 1)
            .int(3, UInt64(s.amp[.gain]!)).int(4, UInt64(s.amp[.level]!)).int(5, UInt64(s.amp[.bass]!)).int(6, UInt64(s.amp[.mid]!)).int(7, UInt64(s.amp[.treble]!))
        if s.captureSlot > 0 { w = w.int(9, UInt64((s.captureSlot - 1) / 5 + 1)).int(11, UInt64((s.captureSlot - 1) % 5 + 1)) }
        if s.cabSlot > 0 { w = w.int(12, UInt64(s.cabSlot)) }
        w = w.int(13, UInt64(s.presetIndex))
        // Fields 14/15/38/39; zeros are elided like on the pedal.
        for slot in FootswitchSlot.allCases where s.footswitch[slot] != 0 { w = w.int(slot.stateField, UInt64(s.footswitch[slot])) }
        if withLists {
            for i in s.captureNames.indices { w = w.bytes(17, s.captureNames[i].isEmpty ? ProtoWriter().string(2, "").build() : captureRecord(s, i)) }
            for (i, p) in s.presetNames.enumerated() { w = w.bytes(18, s.presetEntries[i] ?? presetEntry(p, sounds.indices.contains(i) ? sounds[i] : s).build()) }
            for i in s.irNames { w = w.message(19, ProtoWriter().string(1, i).string(2, "").string(3, i + "/" + s.cabMic + "/\(s.cabPosition - 1)")) }
        }
        w = w.string(24, s.firmware)
        w = w.string(25, s.deviceId ?? "00d0d0d0").int(26, 25).int(27, 10).int(28, 7).int(29, 1)   // 26: the number of capture slots; 27–29 unknown
        w = w.bytes(31, Slot.allCases.map { s.fxOn[$0] == true ? 0 : 1 })
        let capName = s.previewCapture ?? (s.captureSlot > 0 ? s.captureNames[s.captureSlot - 1] : "")
        w = w.message(32, capName.isEmpty ? ProtoWriter().int(1, 0).string(2, s.leftover?.capture ?? "").string(3, s.leftover?.hash ?? "") : ProtoWriter().int(1, 1).string(2, capName).string(3, demoHash(max(0, s.captureSlot - 1))))
        let irName = s.cabName
        w = w.message(33, irName.isEmpty ? ProtoWriter().int(1, 0).string(2, s.leftover?.cab ?? "").string(3, s.leftover?.cabFull ?? "") : ProtoWriter().int(1, 1).string(2, irName).string(3, irName + "/" + s.cabMic + "/\(s.cabPosition - 1)"))
        if s.captureNames.indices.contains(max(0, s.captureSlot - 1)) { w = w.bytes(34, captureRecord(s, max(0, s.captureSlot - 1))) }   // there without a capture too
        w = w.message(35, ProtoWriter().string(1, s.leftover?.cab ?? "").string(2, "").string(3, s.leftover?.cabFull ?? ""))
        if s.currentFootswitch != 0 { w = w.int(40, UInt64(s.currentFootswitch)) }
        if s.dirty { w = w.int(41, 1) }
        w = w.int(42, 128).int(44, UInt64(s.captureVolumeRaw)).float32(46, s.tunerReference)
        for slot in Slot.allCases { if let id = s.fxModel[slot] ?? nil, let v = Varint.read(id, at: 0)?.0 { w = w.int(slot.stateField, v) } }
        let gate = s.gateFraction ?? Float(s.gateReduction + 108) / 255
        if gate != 0 { w = w.float32(53, gate) }
        if !s.gateOn { w = w.int(54, 1) }
        // 2.3+: 55 Global mode, 56 the tempo it plays (global or the preset's), 60 the tempo screen open, 61 an external
        // MIDI clock; zeros left out.
        if s.tempo23, s.tempoGlobal { w = w.int(55, 1) }
        w = w.float32(56, Float(s.tempo23 && s.tempoGlobal ? s.globalTempo : s.tempo))
        if s.tempo23, s.tempoScreenOpen { w = w.int(60, 1) }   // tempoScreenActive
        if s.tempo23, s.externalMidiClock { w = w.int(61, 1) }
        return w.build()
    }
    public static func settings(_ s: DemoState) -> [UInt8] {
        var w = ProtoWriter().int(1, 1).int(3, 1).string(5, s.deviceName).int(6, UInt64(s.ledBrightness)).int(7, 1).int(8, 1).int(11, 0).int(13, 128).int(14, 1)   // 12 was there once, on firmware 2.2.1
        if s.muteInput { w = w.int(15, 1) }     // left out when off, like any protobuf zero
        if let raw = s.muteOutputsRawOverride {
            if raw != 0 { w = w.int(16, raw) }
        } else if s.muteOutputs {
            w = w.int(16, 1)
        }
        return w.float32(17, s.usbVolumeDb).build()
    }
    /// The demo capture kinds, shared by the library reply and the details reply.
    static func kind(_ s: DemoState, _ i: Int) -> (type: String, instrument: String) {
        // "amp_combo" is the word a real pedal reports for a combo (the Electron demo has one too).
        let type = i == 7 ? "combo" : i == 8 ? "amp_combo" : i >= s.captureNames.count - 2 ? "pedal" : i == 9 ? "default" : "amp_head"
        let instrument = [5, 23].contains(i) ? "bass" : i == 9 ? "instrument_not_set" : "guitar"
        return (type, instrument)
    }
    /// The details of the capture in slot `i` (from 0), as the slot list (17) and the state (34) carry them.
    static func captureRecord(_ s: DemoState, _ i: Int) -> [UInt8] {
        let k = kind(s, i), word = s.captureNames[i].split(separator: " ").first.map(String.init) ?? "Demo"
        return ProtoWriter().string(1, demoHash(i)).string(2, s.captureNames[i]).message(4, ProtoWriter().string(1, "NeuralDSP").string(2, "NeuralDSP"))
            .string(6, k.type).string(7, word).string(7, "Demo").int(8, UInt64(4 + i % 5)).string(10, k.instrument).int(11, 1).string(12, "1").int(13, 0).build()
    }
    static func demoHash(_ i: Int) -> String { String(repeating: "0", count: 62) + String(format: "%02x", i) }
    /// Type 18 for a capture slot (1-based): `{1:6 3:1 7:{author} 8:"" 9:hash 10:name 11:record}`, like the trace. Slot 2
    /// answers "null" for its description, as a real pedal does for a capture without one (the Electron demo's slot 2 too);
    /// slot 5's description is a bare Cortex Cloud ID (`demoCloudId`, in 18.8 and the record's 5).
    public static func captureDetails(_ s: DemoState, slot: Int) -> [UInt8] {
        guard slot >= 1, slot <= s.captureNames.count, !s.captureNames[slot - 1].isEmpty else { return ProtoWriter().int(1, 6).int(3, 0).build() }
        let i = slot - 1, name = s.captureNames[i], k = kind(s, i)
        let words = name.split(separator: " ").map(String.init).filter { $0.count > 2 && Int($0) == nil }
        let desc = slot == 2 ? "null" : slot == DemoState.cloudIdSlot ? DemoState.demoCloudId : ""
        let rec = CaptureRecord(hash: demoHash(i), name: name, cloudUUID: "", authorId: "NeuralDSP", authorName: "NeuralDSP", description: slot == 2 ? "" : desc,
                                deviceType: k.type, tags: Array(words.prefix(3)) + ["Demo"], gainType: UInt64(4 + i % 5), instrumentType: k.instrument)
        return ProtoWriter().int(1, 6).int(3, 1).message(7, ProtoWriter().string(1, "NeuralDSP").string(2, "NeuralDSP")).string(8, desc)
            .string(9, rec.hash).string(10, name).bytes(11, rec.encode()).build()
    }
    public static func library(_ s: DemoState) -> [UInt8] {
        var w = ProtoWriter()
        for (i, c) in s.captureNames.enumerated() {
            // Kinds vary like the Electron demo data: combos, pedals, a bass, one with nothing set.
            let (type, instrument) = kind(s, i)
            w = w.message(3, ProtoWriter().string(1, demoHash(i)).string(2, c).message(4, ProtoWriter().string(2, "Neural DSP")).string(6, type).string(10, instrument))
        }
        for i in s.factoryIRs { w = w.string(4, i) }
        for u in s.libraryUser { w = w.message(5, ProtoWriter().string(1, u.hash).string(2, u.name).string(6, "pedal").string(10, "guitar")) }
        for i in s.userIRs { w = w.string(6, i) }
        return w.build()
    }
}

/// Answers writes like the pedal does. Also records every write for assertions.
public actor FakePedal: NanoTransport {
    public private(set) var state: DemoState
    public private(set) var writes: [[UInt8]] = []
    private let hub = NotificationHub()
    private var reassembler = Frame.Reassembler()
    public var replyDelayMs: UInt64 = 5

    /// The sound as last saved: a preset change reloads it, so unsaved edits are dropped like on the real pedal.
    public private(set) var saved: DemoState
    /// `remembersPresets`: every preset keeps its own sound and name, as on a real pedal: a save stores the sound into the
    /// slot it names, a preset change loads that slot, a delete empties it. Off for the demo, where all presets share one
    /// sound. The pedal test kit and its tests run on it.
    public init(state: DemoState = .demo(), remembersPresets: Bool = false) {
        guard remembersPresets else { self.state = state; self.saved = state; return }
        let all = Self.sounds(state)
        stored = all; saved = all[state.presetIndex]; self.state = saved
    }
    /// The same from here on, for a pedal that is connected already.
    public func rememberPresets() { stored = Self.sounds(state); saved = stored[state.presetIndex]; state = saved }
    private static func sounds(_ state: DemoState) -> [DemoState] {
        state.presetNames.enumerated().map { i, name in
            var s = name.isEmpty ? state.emptied() : state
            s.presetIndex = i
            if !name.isEmpty { s.amp[.gain] = 60 + i; s.tempo = state.presetTempos[i] ?? Tempo.defaultBPM }
            s.liveTempo = s.tempo
            return s
        }
    }
    /// One sound per preset with `remembersPresets`, else empty.
    private var stored: [DemoState] = []
    /// Whether emptying a preset clears its expression assignments too is not known; here it does unless told otherwise.
    private var assignmentsOutliveDelete = false
    public func letAssignmentsOutliveDelete() { assignmentsOutliveDelete = true }
    /// Whether a deleted preset still names the capture and the cab it had (bypassed), as one on a real pedal did.
    private var deletesLeaveNames = false
    /// `inList`: its list entry names them too, as right after a delete on firmware 2.3.0 (hardware, 2026-12-23). A preset
    /// deleted long before had the plain empty entry, so both exist.
    public func letDeletesLeaveNames(inList: Bool = false) { deletesLeaveNames = true; leftoversInList = inList }
    private var leftoversInList = false
    /// Everything stored per preset, as bytes (state dump, effect values, expression): equal before and after means no
    /// preset changed.
    public func storedPresets() -> [[UInt8]] {
        stored.enumerated().map { i, sound in
            var s = sound
            s.presetIndex = i; s.dirty = false; s.footswitch = Footswitches(); s.tempoScreenOpen = false; s.auditioning = nil; s.currentFootswitch = 4
            let params = Slot.allCases.flatMap { slot in Self.params(s, slot).flatMap { LE.bytes($0.bitPattern) } }
            return StateEncoder.dump(s, withLists: false) + params + (saved.expression[i] ?? ExpressionAssignments()).replyBody() + Array(state.presetNames[i].utf8)
        }
    }
    /// The power goes off and on: unsaved edits are gone. Whether a mute survives it is not known, so the caller says.
    public func powerCycle(mutesSurvive: Bool) {
        restoreSavedSound(); state.tempo = saved.tempo; state.liveTempo = saved.tempo; state.dirty = false
        if !mutesSurvive { state.muteInput = false; state.muteOutputs = false }
    }

    /// Somebody loads another preset on the pedal. `report`: the pedal says so (29), as it does.
    public func pressFootswitch(to index: Int, report: Bool = true) {
        state.presetIndex = index; state.dirty = false; state.currentFootswitch = state.footswitch.slot(holding: index)?.rawValue ?? 4
        if stored.indices.contains(index) { let e = saved.expression; saved = stored[index]; saved.expression = e }
        restoreSavedSound()
        state.tempo = state.presetTempos[index] ?? Tempo.defaultBPM; state.liveTempo = state.tempo
        if report { notifyAsPedal(type: 29, body: ProtoWriter().int(1, 1).int(4, UInt64(index)).build()) }
    }

    public nonisolated func subscribe() -> AsyncStream<[UInt8]> { hub.subscribe() }
    public func disconnect() { hub.finishAll() }
    public func setReplyDelay(_ ms: UInt64) { replyDelayMs = ms }
    /// Changes the pedal's state from outside (tests, the dev remote): a Cloud IR already there, a refused stop, …
    public func mutate(_ change: @Sendable (inout DemoState) -> Void) { change(&state) }
    /// An unsolicited notification, as if something happened on the pedal (a footswitch preset change, …).
    public func notifyAsPedal(type: UInt32, body: [UInt8]) { reply(body: body, type: type); flush() }

    /// Test hooks, like the Electron demo's: `quietDirty` sends no 115 after an edit; `dropStateReads` leaves state
    /// requests unanswered; `writeDelayMs` keeps each write in flight that long; `refuseSettings` acks 67 with status 0.
    /// `failEdits` makes the write of a live edit fail, as a link in trouble does. `stallCabReads`: the write of a cab read
    /// (95) doesn't come back until the hook is off again, and everything behind it waits.
    /// `dropFXReads` leaves parameter reads (137) unanswered, like a reply lost or late (the session's drain).
    public struct Hooks: Sendable { public var quietDirty = false, dropStateReads = false, refuseSettings = false, refuseSaves = false, confirmsAnotherSave = false, dropFXReads = false, failEdits = false, stallCabReads = false, writeDelayMs: UInt64 = 0
        /// Drops type-65 device settings requests (no type-66 reply).
        public var dropDeviceSettings = false
        /// Accepts type-67 Mute Output writes with ack 1 without actually changing `state.muteOutputs` (tests readback mismatch).
        public var ignoreMuteOutputWrite = false
        /// Drops type-29 preset-change replies for these 0-based preset indices.
        public var failPresetLoads: Set<Int> = []
        /// Refuses a change to these 0-based preset indices as the pedal does (`refusedPresetChange`), whatever field 9 says.
        public var refusePresetLoads: Set<Int> = []
        /// The write of a state question fails: `.refused`, it never reaches the pedal; `.delivered`, it did all the same.
        public enum StateWrites: Sendable { case normal, refused, delivered }
        public var stateWrites = StateWrites.normal
        /// A footswitch assignment is done without a word about it.
        public var silentAssignment = false
        /// It is neither done nor answered.
        public var ignoredAssignment = false
        public init() {} }
    public private(set) var hooks = Hooks()
    /// 0-based preset indices loaded via type-29 preset-change writes (tests assert empty slots are never loaded).
    public private(set) var loadedPresets: [Int] = []
    public func clearLoadedPresets() { loadedPresets.removeAll() }
    /// Changes the answer with the lists on its way out; nil loses it.
    public func setListAnswer(_ change: (@Sendable ([UInt8]) -> [UInt8]?)?) { listAnswer = change }
    private var listAnswer: (@Sendable ([UInt8]) -> [UInt8]?)?
    /// The same for the answer with only the state.
    public func setStateAnswer(_ change: (@Sendable ([UInt8]) -> [UInt8]?)?) { stateAnswer = change }
    private var stateAnswer: (@Sendable ([UInt8]) -> [UInt8]?)?
    /// Answers with only the state wait, as they were when asked for, until this is off again.
    public func holdStates(_ on: Bool) {
        holdsStates = on
        if !on { for body in heldStates { reply(body: body, type: 2) }; heldStates = []; flush() }
    }
    private var holdsStates = false, heldStates: [[UInt8]] = []
    /// Parameter reads (137) of a block that was off: the real pedal crashed on one, so the editor must never send them.
    public private(set) var bypassedReads = 0
    public func setHooks(_ h: Hooks) { hooks = h }
    /// The answers (30) of a real pedal on 2.3.0 to a preset change: `06 C0 08 01 1E 00 00 00` and `08 C0 08 01 20 01 1E 00 00 00`.
    static let refusedPresetChange = ProtoWriter().int(1, 1).build(), acceptedPresetChange = ProtoWriter().int(1, 1).int(4, 1).build()
    /// Runs, and is waited for, before a write reaches the pedal (the tests hold one back here); what it throws fails the write.
    public func setWriteGate(_ gate: (@Sendable ([UInt8]) async throws -> Void)?) { writeGate = gate }
    private var writeGate: (@Sendable ([UInt8]) async throws -> Void)?
    /// Replies of these types get lost.
    public func setLostReplies(_ types: Set<UInt32>) { lostReplies = types }
    private var lostReplies: Set<UInt32> = []
    /// The tempo changes on the pedal itself (hold footswitch I and tap): it plays it and says so with an unsolicited echo.
    public func tapTempoOnPedal(bpm: Double) {
        state.liveTempo = Tempo.clamp(bpm)
        reply(body: Self.tempoEcho(state.liveTempo), type: MessageType.tempo.rawValue)
        flush()
    }
    /// An effect stored in the preset by other means (another app, a newer firmware): `id` is the raw varint bytes,
    /// possibly one the editor's list doesn't know. The caller re-reads the state to see it.
    public func setModelOnPedal(_ slot: Slot, id: [UInt8]) {
        state.fxModel[slot] = .some(id); saved.fxModel[slot] = .some(id); state.fxParams[slot] = nil
    }
    /// The pedal in Global mode, or with an external MIDI clock running (NanOS 2.3+ test hooks); the editor sees it on its
    /// next state read.
    public func setTempoHooks(global: Bool? = nil, midiClock: Bool? = nil, screenOpen: Bool? = nil) {
        if let screenOpen { state.tempoScreenOpen = screenOpen }
        if let global { state.tempoGlobal = global }
        if let midiClock { state.externalMidiClock = midiClock }
    }
    /// NanOS 2.3.0 as measured (2026-11-17): `3:0` only closes; the first `3:1` after a close only opens and is answered
    /// `{1:1 3:1 5:bpm}` with the tempo it had; later `3:1` frames set the mode (field 4) and the tempo (clamped 40–240,
    /// decimals kept; ignored under an external clock), which marks the preset edited (writing the stored value back
    /// clears it; in Global mode the global tempo changes and nothing is edited). No echo after those writes. Every
    /// `3:1` frame, the open one included, replaces the metronome with fields 7–11; a missing field falls back to its
    /// protocol default (volume 0, muted false, time signature 0, note 0, sound 0): heard on the pedal 2026-11-18, a tempo
    /// frame without them reset the subdivision to 1/4 and the volume to 0 dB.
    private func tempoScreen(_ f: ProtoFields) {
        guard f.int(3) == 1 else { state.tempoScreenOpen = false; return }
        state.pedalMetronome = PedalMetronome(muted: f.int(8) == 1, volume: Double(f.first(7)?.float32 ?? 0), timeSig: Int(f.int(9) ?? 0),
                                              note: Int(f.int(10) ?? 0), sound: Int(f.int(11) ?? 0))
        guard state.tempoScreenOpen else {
            state.tempoScreenOpen = true
            reply(body: Self.tempoEcho(state.tempoGlobal ? state.globalTempo : state.tempo), type: MessageType.tempo.rawValue)
            return
        }
        state.tempoGlobal = f.int(4) == 1
        guard let raw = f.first(5)?.float32, !state.externalMidiClock else { return }
        let v = min(Tempo23.range.upperBound, max(Tempo23.range.lowerBound, Double(raw)))
        if state.tempoGlobal { state.globalTempo = v; return }
        state.liveTempo = v
        if !Self.close(v, state.tempo) { state.tempo = v; edited() }
    }
    /// `{1: 1, 3: 1, 5: bpm}`, as recorded (`08 01 18 01 2D …`).
    static func tempoEcho(_ bpm: Double) -> [UInt8] { ProtoWriter().int(1, 1).int(3, 1).float32(5, Float(bpm)).build() }

    // Replies are queued during write() and emitted later, in order, like the real pedal's notifications.
    private var pending: [(body: [UInt8], type: UInt32)] = []
    private func reply(body: [UInt8], type: UInt32) {
        if !lostReplies.contains(type) { pending.append((oddAnswers.values.first { $0.done && $0.type == type }?.body ?? body, type)) }
    }
    /// A message of type `request` is answered with exactly this, whether the pedal does what it says (`done`) or not.
    public func setOddAnswer(to request: UInt32, _ body: [UInt8], type: UInt32, done: Bool) { oddAnswers[request] = (body, type, done) }
    public func noOddAnswers() { oddAnswers = [:] }
    private var oddAnswers: [UInt32: (body: [UInt8], type: UInt32, done: Bool)] = [:]
    /// A delete is answered with a status that isn't 1, and nothing is deleted.
    public func refuseDeletes(_ on: Bool) { refusesDeletes = on }
    private var refusesDeletes = false
    private func dirty(_ on: Bool) { state.dirty = on; reply(body: on ? ProtoWriter().int(3, 1).build() : [], type: 115) }
    /// After an edit the pedal reports whether the preset still matches what is saved: an edit put back is clean again.
    private func edited() {
        state.dirty = !matchesSaved()
        if !hooks.quietDirty { reply(body: state.dirty ? ProtoWriter().int(1, 1).int(3, 1).build() : ProtoWriter().int(1, 1).build(), type: 115) }
    }
    private func matchesSaved() -> Bool {
        var same = state.amp == saved.amp && state.captureVolumeRaw == saved.captureVolumeRaw && state.captureSlot == saved.captureSlot
        same = same && state.cabSlot == saved.cabSlot && state.cabMic == saved.cabMic && state.cabPosition == saved.cabPosition
        same = same && Self.close(state.cabLevelDb, saved.cabLevelDb) && Self.close(state.cabHighPassHz, saved.cabHighPassHz) && Self.close(state.cabLowPassHz, saved.cabLowPassHz)
        same = same && state.gateOn == saved.gateOn && state.gateReduction == saved.gateReduction && state.gateFraction == saved.gateFraction && state.fxModel == saved.fxModel && state.fxOn == saved.fxOn
        for slot in Slot.allCases where same { same = Self.params(state, slot) == Self.params(saved, slot) }
        return same && state.expression == saved.expression && Self.close(state.tempo, saved.tempo)
    }
    private static func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.01 }
    /// A block's parameters as the pedal holds them (the model's defaults until one is written).
    private static func params(_ s: DemoState, _ slot: Slot) -> [Float] {
        if let p = s.fxParams[slot] { return p }
        let model = (s.fxModel[slot] ?? nil).flatMap { id in Models.byId(id.map { String(format: "%02X", $0) }.joined(), in: slot.rawValue) }
        return model?.defaultWireFloats ?? []
    }
    /// 143: the presets (and what the pedal stores per preset) move by insertion; the current preset and the footswitch
    /// slots follow the presets they point at.
    private func movePresets(from: Int, to: Int) {
        let n = state.presetNames.count
        func remap<V>(_ d: [Int: V]) -> [Int: V] { Dictionary(uniqueKeysWithValues: d.map { (PresetMove.newIndex(of: $0.key, from: from, to: to), $0.value) }) }
        state.presetNames = PresetMove.apply(state.presetNames, from: from, to: to)
        state.presetTempos = remap(state.presetTempos)
        if !stored.isEmpty { stored = PresetMove.apply(stored, from: from, to: to) }
        state.expression = remap(state.expression); saved.expression = remap(saved.expression)
        state.presetIndex = PresetMove.newIndex(of: state.presetIndex, from: from, to: to)
        for slot in FootswitchSlot.allCases where state.footswitch[slot] < n {
            state.footswitch[slot] = PresetMove.newIndex(of: state.footswitch[slot], from: from, to: to)
        }
        saved.presetNames = state.presetNames; saved.presetIndex = state.presetIndex; saved.footswitch = state.footswitch
    }

    // MARK: pedal-side changes (live reports; the dev remote's /live and the tests)

    /// The expression pedal's last position (nil = never moved): FX amounts it drives read back moved.
    public private(set) var expressionPosition: Int?
    /// Sends any frame as if the pedal had (e.g. a report the editor has to read back).
    public func notify(type: UInt32, body: [UInt8]) { reply(body: body, type: type); flush() }
    /// A knob turned on the pedal: 26 `{1:1 3:control 4:raw 6:1}` with zeros left out, then the dirty report.
    public func turnOnPedal(_ control: LiveControl, raw: Int) {
        let v = max(0, min(255, raw))
        let id: Int
        if case .gateReduction = control { state.gateFraction = nil }
        switch control {
        case .amp(let k): state.amp[k] = v; id = Int(k.writeId)
        case .captureVolume: state.captureVolumeRaw = v; id = 10
        case .gateReduction: state.gateReduction = v - 108; id = 11   // outside 0–100 too, as the official app writes it
        }
        reply(body: Self.report26(id: id, raw: v), type: 26)
        edited(); flush()
    }
    /// An FX parameter turned on the pedal: 99 `{1:1 3:slot 4:index 5:raw f32}` (zeros left out), its type-26
    /// companion (control 6, the same raw value), then the dirty report.
    public func turnFXOnPedal(_ slot: Slot, index: Int, raw: Float) {
        let v = max(0, min(255, raw))
        var p = state.fxParams[slot] ?? Self.params(state, slot); while p.count <= index { p.append(0) }; p[index] = v / 255; state.fxParams[slot] = p
        var w = ProtoWriter().int(1, 1)
        if slot.modelSlot > 0 { w = w.int(3, slot.modelSlot) }
        if index > 0 { w = w.int(4, UInt64(index)) }
        if v > 0 { w = w.float32(5, v) }
        reply(body: w.build(), type: 99)
        reply(body: Self.report26(id: 6, raw: Int(v.rounded())), type: 26)
        edited(); flush()
    }
    /// A footswitch, the expression pedal's switch or a USB MIDI CC switched a block: 31 `{1:1 3:enable slot 4:0|1}`
    /// (on = 0, left out), then the dirty report.
    public func bypassOnPedal(_ slot: Slot, on: Bool) {
        state.fxOn[slot] = on
        var w = ProtoWriter().int(1, 1).int(3, slot.enableSlot)
        if !on { w = w.int(4, 1) }
        reply(body: w.build(), type: 31)
        edited(); flush()
    }
    /// The expression pedal moved: 64 `{1:1 3:2 4:position}` (heel: 4 left out). The stored preset doesn't change.
    public func expressionOnPedal(position: Int) {
        let v = max(0, min(255, position))
        expressionPosition = v
        var w = ProtoWriter().int(1, 1).int(3, 2)
        if v > 0 { w = w.int(4, UInt64(v)) }
        reply(body: w.build(), type: 64)
        flush()
    }
    static func report26(id: Int, raw: Int) -> [UInt8] {
        var w = ProtoWriter().int(1, 1)
        if id > 0 { w = w.int(3, UInt64(id)) }
        if raw > 0 { w = w.int(4, UInt64(raw)) }
        return w.int(6, 1).build()
    }
    /// What a parameter read (137) shows for an FX block the expression pedal drives: its Mix or Amount (else its first
    /// parameter) at the pedal's position, between the assignment's heel and toe.
    private func expressionDriven(_ slot: Slot, _ floats: [Float]) -> [Float] {
        guard let pos = expressionPosition, let target = ExpressionAssignments.RangeTarget.allCases.first(where: { $0.slot == slot }),
              let range = state.expression[state.presetIndex]?.ranges[target], !floats.isEmpty else { return floats }
        let model = (state.fxModel[slot] ?? nil).flatMap { id in Models.byId(id.map { String(format: "%02X", $0) }.joined(), in: slot.rawValue) }
        let names = ["mix", "amount"]
        let i = model.map { m in m.params.first { names.contains($0.name.lowercased()) }?.wireIndex ?? m.params.first?.wireIndex ?? 0 } ?? 0
        guard i < floats.count else { return floats }
        let t = Double(range.inverted ? 255 - pos : pos) / 255
        var out = floats
        out[i] = Float((Double(range.min) + t * Double(range.max - range.min)) / 255)
        return out
    }
    /// Puts the saved sound back (names, index and the library are kept).
    private func restoreSavedSound() {
        state.amp = saved.amp; state.captureVolumeRaw = saved.captureVolumeRaw; state.captureSlot = saved.captureSlot
        state.leftover = saved.leftover
        state.cabSlot = saved.cabSlot; state.cabLevelDb = saved.cabLevelDb; state.cabHighPassHz = saved.cabHighPassHz; state.cabLowPassHz = saved.cabLowPassHz
        state.cabMic = saved.cabMic; state.cabPosition = saved.cabPosition; state.gateOn = saved.gateOn; state.gateReduction = saved.gateReduction; state.gateFraction = saved.gateFraction
        state.fxModel = saved.fxModel; state.fxOn = saved.fxOn; state.fxParams = saved.fxParams
        state.expression = saved.expression
    }
    /// Replies not handed out yet. A real link that drops loses them; a test that reconnects waits for 0 instead.
    public private(set) var repliesInFlight = 0
    private var lastFlush: [UInt64: Task<Void, Never>] = [:]
    private func flush() {
        let out = pending; pending = []
        guard !out.isEmpty else { return }
        let delay = replyDelayMs, before = lastFlush[delay]
        repliesInFlight += 1
        lastFlush[delay] = Task { [hub] in
            try? await Task.sleep(for: .milliseconds(delay))
            await before?.value   // in the order they were made, unless the delay was changed in between
            for r in out { for chunk in Frame.chunks(body: r.body, type: r.type, pad: false) { hub.yield(chunk) } }
            repliesInFlight -= 1
        }
    }

    public func write(_ bytes: [UInt8]) async throws {
        if hooks.writeDelayMs > 0 { try await Task.sleep(for: .milliseconds(hooks.writeDelayMs)) }
        try Task.checkCancellation()
        if hooks.failEdits, let type = Frame.type(of: bytes), [26, 28, 31, 94, 99, 136].contains(type) { throw TransportError.notConnected }
        try await writeGate?(bytes)
        try Task.checkCancellation()
        while hooks.stallCabReads, Frame.type(of: bytes) == 95 { try await Task.sleep(for: .milliseconds(20)) }
        try Task.checkCancellation()
        let failsState = hooks.stateWrites != .normal && bytes == Writes.stateRequest
        if failsState, hooks.stateWrites == .refused { throw TransportError.notConnected }
        try await take(bytes)
        if failsState { throw TransportError.notConnected }
    }
    private func take(_ bytes: [UInt8]) async throws {
        defer { flush() }
        writes.append(bytes)
        // Streamed messages: capture uploads here; Cloud IRs (15) and capture previews (150) in DemoTransfers.swift.
        if bytes.count >= 2, bytes[1] & 0xC0 != 0xC0 {
            guard let whole = reassembler.feed(bytes) else { return }
            guard whole.type == MessageType.uploadCapture.rawValue else {
                for r in state.answerTransfer(type: whole.type, body: whole.body) ?? [] { reply(body: r.body, type: r.type) }
                return
            }
            let rec = CaptureRecord.decode(ProtoFields.parse(whole.body).message(4) ?? ProtoFields.parse([]))
            state.libraryUser.append((rec.name, rec.hash))
            let record = ProtoWriter().int(1, UInt64(state.libraryUser.count - 1)).string(2, rec.name).string(3, rec.hash)
            reply(body: ProtoWriter().int(1, 6).int(3, 1).message(4, record).build(), type: 14)
            return
        }
        guard let type = Frame.type(of: bytes), let body = Frame.body(of: bytes) else { return }
        let f = ProtoFields.parse(body)
        if let odd = oddAnswers[type], !odd.done { reply(body: odd.body, type: odd.type); return }
        switch type {
        case 1:   // metadata (1:3 only) or state request
            if f.int(3) != nil, hooks.dropStateReads { break }
            let answer = StateEncoder.dump(state, withLists: f.int(3) == nil, sounds: stored)
            if f.int(3) != nil, holdsStates { heldStates.append(answer); break }
            if let change = f.int(3) == nil ? listAnswer : stateAnswer { if let changed = change(answer) { reply(body: changed, type: 2) }; break }
            reply(body: answer, type: 2)
        case 3 where hooks.confirmsAnotherSave: reply(body: ProtoWriter().int(3, (f.int(3) ?? 0) + 1).int(4, 1).build(), type: 4)
        case 3 where hooks.refuseSaves: reply(body: ProtoWriter().int(3, f.int(3) ?? 0).build(), type: 4)
        case 3 where !stored.isEmpty:   // save into the slot it names; the current preset stays loaded
            let i = Int(f.int(3) ?? 0), ok = stored.indices.contains(i)
            if ok {
                stored[i] = state; stored[i].dirty = false
                state.presetNames[i] = f.string(5) ?? ""
                state.presetTempos[i] = state.tempo
                saved.expression[i] = state.expression[state.presetIndex]
                state.expression[i] = state.expression[state.presetIndex]
                if i == state.presetIndex { let e = saved.expression; saved = stored[i]; saved.expression = e }
            }
            reply(body: ProtoWriter().int(1, 6).int(3, UInt64(i)).int(4, ok ? 1 : 0).build(), type: 4)
            dirty(false)
        case 3:   // save
            state.presetTempos[Int(f.int(3) ?? 0)] = state.tempo
            state.dirty = false; saved = state
            reply(body: ProtoWriter().int(3, f.int(3) ?? 0).int(4, 1).build(), type: 4)
            dirty(false)
        case 26:  // knobs
            let id = f.int(3) ?? 0, v = Int(f.int(4) ?? 0)
            if let knob = AmpKnob.allCases.first(where: { $0.writeId == id }) { state.amp[knob] = v }
            else if id == 10 { state.captureVolumeRaw = v } else if id == 11 { state.gateReduction = v - 108; state.gateFraction = nil }
            edited()
        case 28:  // slot select
            let what = f.int(3) ?? 0, v = Int(f.int(4) ?? 0)
            if what == 4 { state.captureSlot = v + 1 } else if what == 1 { state.captureSlot = 0 } else if what == 3 { state.cabSlot = v }
            edited()
        case 31:  // enable
            let slot = f.int(3) ?? 0, on = (f.int(4) ?? 0) == 0
            if slot == 9 { state.gateOn = on } else if let s = Slot.allCases.first(where: { $0.enableSlot == slot }) { state.fxOn[s] = on }
            edited()
        case 99:  // fx param
            if let s = Slot.allCases.first(where: { $0.modelSlot == (f.int(3) ?? 99) }), let idx = f.int(4), let v = f.first(5)?.float32 {
                var p = state.fxParams[s] ?? Self.params(state, s); while p.count <= Int(idx) { p.append(0) }; p[Int(idx)] = v; state.fxParams[s] = p
            }
            edited()
        case 136: // fx model: raw varint id after `18 slot 20`
            if let s = Slot.allCases.first(where: { $0.modelSlot == (f.int(3) ?? 99) }) { state.fxModel[s] = Varint.encode(f.int(4) ?? 0); state.fxParams[s] = nil }
            edited()
        case 137: // fx refresh → type 138 { 1: 6, 4: floats }
            let s = Slot.allCases.first { $0.modelSlot == (f.int(3) ?? 99) }
            let model = s.flatMap { slot in (state.fxModel[slot] ?? nil).flatMap { id in Models.byId(id.map { String(format: "%02X", $0) }.joined(), in: slot.rawValue) } }
            if let s, state.fxOn[s] != true { bypassedReads += 1 }
            if hooks.dropFXReads { break }
            var floats = s.flatMap { state.fxParams[$0] } ?? model?.defaultWireFloats ?? []
            if let s { floats = expressionDriven(s, floats) }
            var bytes: [UInt8] = []; for x in floats { bytes += LE.bytes(x.bitPattern) }
            reply(body: ProtoWriter().int(1, 6).bytes(4, bytes).build(), type: 138)
        case 94:  // cab params / mic
            if let v = f.first(5)?.float32 { state.cabLevelDb = Cab.levelNormalizedToDb(Double(v)) }
            if let v = f.first(6)?.float32 { state.cabHighPassHz = Cab.normalizedToHighPass(Double(v)) }
            if let v = f.first(7)?.float32 { state.cabLowPassHz = Cab.normalizedToLowPass(Double(v)) }
            if let m = f.message(3) { if let mic = m.string(4) { state.cabMic = mic }; if let p = m.int(3) { state.cabPosition = Int(p) + 1 } }
            edited()
        case 95:  // cab refresh → type 96
            let name = state.cabName
            let rec = ProtoWriter().int(1, UInt64(max(0, state.cabSlot - 1))).string(2, name).int(3, UInt64(state.cabPosition - 1)).string(4, state.cabMic).string(5, name + "/" + state.cabMic + "/\(state.cabPosition - 1)")   // 0-based in the name, as on the pedal
            var p = ProtoWriter()   // zeros left out: the lowest high pass, in both recordings
            for (n, v) in [(1, Cab.levelDbToNormalized(state.cabLevelDb)), (2, Cab.highPassToNormalized(state.cabHighPassHz)), (3, Cab.lowPassToNormalized(state.cabLowPassHz))] where Float(v) != 0 { p = p.float32(n, Float(v)) }
            var w = ProtoWriter().int(1, 6).int(3, 1).message(5, rec)
            for mic in ["Condenser 184", "Dynamic 421", "Dynamic 57", "Ribbon 121", "Ribbon 160"] { w = w.string(7, mic) }
            reply(body: w.message(8, p).build(), type: 96)
        case 50:  // delete preset → empty slot, notice 31, ack 51
            let i = Int(f.int(3) ?? 0)
            if refusesDeletes { reply(body: ProtoWriter().int(1, 6).int(3, UInt64(i)).int(4, 0).build(), type: 51); break }
            if i < state.presetNames.count { state.presetNames[i] = "" }
            if stored.indices.contains(i) {
                let old = stored[i]; stored[i] = state.emptied()
                if deletesLeaveNames, old.captureSlot > 0, old.cabSlot > 0 {
                    let cab = old.cabName
                    stored[i].leftover = .init(capture: old.captureNames[old.captureSlot - 1], hash: StateEncoder.demoHash(old.captureSlot - 1), cab: cab, cabFull: cab + "/" + old.cabMic + "/\(old.cabPosition - 1)")
                    stored[i].leftoverInList = leftoversInList
                }
                state.presetTempos[i] = nil
                if !assignmentsOutliveDelete { state.expression[i] = nil; saved.expression[i] = nil }
            }
            reply(body: ProtoWriter().int(1, 1).build(), type: 31)
            reply(body: ProtoWriter().int(1, 6).int(3, UInt64(i)).int(4, 1).build(), type: 51)
        case 29 where f.int(4).map({ Int32(truncatingIfNeeded: $0) < 0 }) == true:   // footswitch assignment (field 4 = −1)
            if hooks.ignoredAssignment { break }
            for slot in FootswitchSlot.allCases {
                if let v = f.int(slot.presetSlotsField), Int32(truncatingIfNeeded: v) >= 0 { state.footswitch[slot] = Int(v) }
            }
            // The pedal reloads the current preset as stored: unsaved edits are gone (phone trace, PROTOCOL-NOTES §10).
            restoreSavedSound(); state.dirty = false
            if hooks.silentAssignment { break }
            reply(body: ProtoWriter().int(1, 1).build(), type: 115)
            reply(body: ProtoWriter().int(1, 1).build(), type: 31)
            reply(body: ProtoWriter().int(1, 1).int(4, 1).build(), type: 30)
        case 29:  // preset change (the footswitch slots stay as they are)
            let target = Int(f.int(4) ?? 0)
            // Firmware 2.3.0 refuses the slots IIA and IIB (2, 3) in field 9 and stays where it is (hardware, 2026-12-22).
            if [2, 3].contains(f.int(9) ?? 0) || hooks.refusePresetLoads.contains(target) { reply(body: Self.refusedPresetChange, type: 30); break }
            loadedPresets.append(target)
            // Apply the preset switch BEFORE checking failPresetLoads so tests accurately model
            // a delivered BLE switch whose type-30 reply was lost on the wire!
            state.presetIndex = target; state.dirty = false; state.currentFootswitch = Int(min(f.int(9) ?? 0, 4))
            if stored.indices.contains(state.presetIndex) { let e = saved.expression; saved = stored[state.presetIndex]; saved.expression = e }
            restoreSavedSound()
            state.tempo = state.presetTempos[state.presetIndex] ?? Tempo.defaultBPM; state.liveTempo = state.tempo
            if hooks.failPresetLoads.contains(target) { break }
            reply(body: Self.acceptedPresetChange, type: 30)
            dirty(false)
        case 111: // rename
            let idx = Int(f.int(3) ?? 0); if idx < state.presetNames.count, let n = f.string(4) { state.presetNames[idx] = n }
            reply(body: ProtoWriter().int(3, UInt64(idx)).int(4, 1).build(), type: 112)
        case 76:  reply(body: StateEncoder.library(state), type: 77)
        case 80, 78:
            let slot = Int(f.int(3) ?? 0) + 1
            let item = f.message(4) ?? f.message(5)
            if let name = item?.string(2) {
                if type == 80, slot <= state.captureNames.count { state.captureNames[slot - 1] = name }
                if type == 78, slot <= state.irNames.count { state.irNames[slot - 1] = name }
            }
            reply(body: ProtoWriter().int(1, 6).int(3, 1).build(), type: type == 80 ? 81 : 79)
        case 46:  // device info → 47 {1:1 3:1 4:"" 5:firmware 6:serial 7:64 hex}
            let hash = SHA256.hash(data: Data(String(f.int(3) ?? 0).utf8)).map { String(format: "%02x", $0) }.joined()   // 64 hex, new per request like the pedal's
            reply(body: ProtoWriter().int(1, 1).int(3, 1).string(4, "").string(5, state.firmware).string(6, state.serial).string(7, hash).build(), type: 47)
        case 91:  // keep-alive → 92 {1:3 3:1 5:build 6:serial 7:name}
            reply(body: ProtoWriter().int(1, 3).int(3, 1).string(5, state.firmware + "+demo").string(6, state.serial).string(7, state.deviceName).build(), type: 92)
        case 65:  // settings → 66, the shape of the trace's first reply (unverified fields as read there)
            if hooks.dropDeviceSettings { break }
            reply(body: StateEncoder.settings(state), type: 66)
        case 67 where hooks.refuseSettings:   // settings write refused → 68 {1:1 3:0}, nothing changes
            reply(body: ProtoWriter().int(1, 1).int(3, 0).build(), type: 68)
        case 67:  // settings write → 68
            if let b = f.int(4) { state.ledBrightness = Int(min(b, 255)) }
            if let v = f.first(14)?.float32 { state.usbVolumeDb = v }
            if let v = f.int(Monitor.input.writeField) { state.muteInput = v != 0 }
            if let v = f.int(Monitor.outputs.writeField), !hooks.ignoreMuteOutputWrite { state.muteOutputs = v != 0 }
            reply(body: ProtoWriter().int(1, 1).int(3, 1).build(), type: 68)
        case 17:  // capture details → 18
            let slot = Int(f.int(3) ?? 0) + 1
            reply(body: StateEncoder.captureDetails(state, slot: slot), type: 18)
        case 145 where state.tempo23: tempoScreen(f)   // NanOS 2.3+ (DECISIONS #41)
        case 145: // tempo (PROTOCOL-NOTES §11)
            if let bpm = f.first(5)?.float32.map({ Tempo.clamp(Double($0)) }) {
                if f.int(3) == 0 {
                    state.tempo = bpm; edited()                    // into the preset: dirty, no echo (as recorded)
                } else {
                    state.liveTempo = bpm                          // live: echo, preset stays clean. The real pedal echoes
                    reply(body: Self.tempoEcho(bpm), type: 145)    // only the first write of a drag; echoing every one is harmless.
                }
            } else {
                reply(body: Self.tempoEcho(state.liveTempo), type: 145)   // query
            }
        case 60:  // expression read → notice 64, reply 61 (as in the phone-app trace)
            let i = Int(f.int(3) ?? 0)
            reply(body: ProtoWriter().int(1, 1).int(3, 2).build(), type: 64)
            reply(body: (state.expression[i] ?? ExpressionAssignments()).replyBody(), type: 61)
        case 62:  // expression save: replaces the set → ack 63, dirty 115
            let (i, set) = ExpressionAssignments.parse(save: body)
            state.expression[i] = set.isEmpty ? nil : set
            reply(body: ProtoWriter().int(1, 1).int(3, 1).build(), type: 63)
            edited()
        case 143: // preset move → 115 dirty, 144, 115 clean (as the contributor's trace shows, PROTOCOL-NOTES §14)
            let from = Int(f.int(3) ?? 0), to = Int(f.int(4) ?? 0)
            let ok = from != to && state.presetNames.indices.contains(from) && state.presetNames.indices.contains(to)
            reply(body: ProtoWriter().int(1, 1).int(3, 1).build(), type: 115)
            if ok { movePresets(from: from, to: to) }
            reply(body: ProtoWriter().int(1, 6).int(3, UInt64(from)).int(4, UInt64(to)).int(5, ok ? 1 : 0).build(), type: PresetMove.reply)
            reply(body: ProtoWriter().int(1, 1).build(), type: 115)
        case 127: // tuner: echo; "on" carries the reference pitch
            state.tunerOn = (f.int(4) ?? 0) == 1
            if state.tunerOn, let hz = f.first(5)?.float32 { state.tunerReference = hz }
            reply(body: body, type: 127)
        default:  // transfers that fit one write, auditions, IR delete (DemoTransfers.swift)
            for r in state.answerTransfer(type: type, body: body) ?? [] { reply(body: r.body, type: r.type) }
        }
    }
}
