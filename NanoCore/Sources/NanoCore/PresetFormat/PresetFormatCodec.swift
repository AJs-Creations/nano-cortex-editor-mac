// Single-preset export (serializer), filename sanitization, import planner,
// and read-back verification for the shared nano-preset format (1.0).
//
// Headless and UI-free inside NanoCore so Mac and future iOS stay aligned.

import Foundation

// MARK: - Filename sanitization

public enum PresetFileName {
    private static let windowsReserved: Set<String> = [
        "con", "prn", "aux", "nul", "conin$", "conout$", "clock$",
        "com0", "com1", "com2", "com3", "com4", "com5", "com6", "com7", "com8", "com9",
        "lpt0", "lpt1", "lpt2", "lpt3", "lpt4", "lpt5", "lpt6", "lpt7", "lpt8", "lpt9",
    ]

    /// Returns a safe default file name ending in `.nano-preset.json`.
    public static func suggested(for presetName: String) -> String {
        var base = ""
        for scalar in presetName.unicodeScalars {
            let v = scalar.value
            if v <= 0x1F || v == 0x7F { continue }
            switch scalar {
            case "/", "\\", ":", "<", ">", "\"", "|", "?", "*":
                base.append("-")
            default:
                base.unicodeScalars.append(scalar)
            }
        }
        // Collapse repeated whitespace and trim leading/trailing spaces and dots.
        base = base.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        while base.hasPrefix(".") || base.hasPrefix(" ") { base.removeFirst() }
        while base.hasSuffix(".") || base.hasSuffix(" ") { base.removeLast() }
        if base.count > 80 { base = String(base.prefix(80)).trimmingCharacters(in: .whitespaces) }
        if base.isEmpty || windowsReserved.contains(base.lowercased()) {
            base = "preset"
        }
        return "\(base).nano-preset.json"
    }
}

// MARK: - Export

public struct PresetExportSnapshot: Sendable {
    public struct CabSnapshot: Sendable {
        public var on: Bool
        public var slot: Int
        public var fromLibrary: Bool
        public var name: String
        public var mic: String?
        public var position: Int?
        public var levelDb: Double
        public var highPassHz: Double
        public var lowPassHz: Double
        public var toneKnown: Bool

        public init(
            on: Bool, slot: Int, fromLibrary: Bool, name: String,
            mic: String?, position: Int?,
            levelDb: Double, highPassHz: Double, lowPassHz: Double, toneKnown: Bool
        ) {
            self.on = on; self.slot = slot; self.fromLibrary = fromLibrary; self.name = name
            self.mic = mic; self.position = position
            self.levelDb = levelDb; self.highPassHz = highPassHz; self.lowPassHz = lowPassHz
            self.toneKnown = toneKnown
        }
    }

    public var presetName: String
    public var state: StateDump
    public var blocks: [Slot: FXSlotState]
    public var cab: CabSnapshot
    public var tempo: Double
    public var expression: ExpressionAssignments?
    public var library: Library?
    public var captureCloudId: String?
    public var captureAuthor: String?
    /// The editor's own version for `origin.appVersion`; nil is written as null, never as a made-up number.
    public var appVersion: String?
    public var exportedAt: Date
    public var includeRaw: Bool
    public var metaAuthor: String?
    public var metaDescription: String?
    /// Backup mode: allows library-loaded cabs without reported cab tone and active FX whose values could not be read
    /// (recorded as `unread: true`, making the preset `partial` rather than failing the whole backup entry).
    public var backupMode: Bool

    public init(
        presetName: String,
        state: StateDump,
        blocks: [Slot: FXSlotState],
        cab: CabSnapshot,
        tempo: Double,
        expression: ExpressionAssignments?,
        library: Library? = nil,
        captureCloudId: String? = nil,
        captureAuthor: String? = nil,
        appVersion: String? = nil,
        exportedAt: Date = Date(),
        includeRaw: Bool = true,
        metaAuthor: String? = nil,
        metaDescription: String? = nil,
        backupMode: Bool = false
    ) {
        self.presetName = presetName
        self.state = state
        self.blocks = blocks
        self.cab = cab
        self.tempo = tempo
        self.expression = expression
        self.library = library
        self.captureCloudId = captureCloudId
        self.captureAuthor = captureAuthor
        self.appVersion = appVersion
        self.exportedAt = exportedAt
        self.includeRaw = includeRaw
        self.metaAuthor = metaAuthor
        self.metaDescription = metaDescription
        self.backupMode = backupMode
    }
}

public enum PresetExportFailure: Error, Equatable, Sendable {
    case unreportedGate
    case unreadActiveCab
    case unreadActiveEffect(slot: Slot, name: String)
    case undecodableEffect(slot: Slot, rawId: String)
    case missingCaptureReference
    case missingCabReference
    case invalidOutput(String)

    public var message: String {
        switch self {
        case .unreportedGate:
            "Cannot export preset: the pedal did not report its gate reduction value."
        case .unreadActiveCab:
            "Cannot export preset: the pedal has not reported the active cab’s level and filter values yet."
        case .unreadActiveEffect(let slot, let name):
            "Cannot export preset: active effect “\(name)” (\(slot.rawValue)) is switched on, but its parameter values have not been read from the pedal yet."
        case .undecodableEffect(let slot, let rawId):
            "Cannot export preset: effect in \(slot.rawValue) has an undecodable effect id (“\(rawId)”)."
        case .missingCaptureReference:
            "Cannot export preset: the active capture’s name or hash is not known yet."
        case .missingCabReference:
            "Cannot export preset: the active cab / IR’s name is not known yet."
        case .invalidOutput(let detail):
            "Export self-check failed: \(detail)"
        }
    }
}

public struct PresetExportOutput: Equatable, Sendable {
    public let json: String
    public let data: Data
    public let warnings: [String]
    public let unreadSlots: [Slot]
    public let bypassedUnreadSlots: [Slot]

    public init(json: String, data: Data, warnings: [String], unreadSlots: [Slot] = [], bypassedUnreadSlots: [Slot] = []) {
        self.json = json
        self.data = data
        self.warnings = warnings
        self.unreadSlots = unreadSlots
        self.bypassedUnreadSlots = bypassedUnreadSlots
    }
}

public enum PresetExporter {
    /// Serializes a pedal snapshot to canonical pretty-printed `nano-preset` `1.0` JSON
    /// along with any export notes (such as fractional gate raw rounding or unread bypassed cab tone).
    /// Refuses lossy exports when required live values (gate reduction, active cab tone, unread active FX,
    /// undecodable unknown FX id, or missing active capture/cab references) were not reported by the pedal.
    /// Never includes pedal serial number, pedal name, or capture binary files.
    public static func export(_ snap: PresetExportSnapshot) -> Result<PresetExportOutput, PresetExportFailure> {
        if snap.state.gate.value == nil {
            return .failure(.unreportedGate)
        }
        if snap.cab.on && !snap.cab.toneKnown && !(snap.backupMode && snap.cab.fromLibrary) {
            return .failure(.unreadActiveCab)
        }
        if snap.state.captureOn && snap.state.captureName.isEmpty && !isValidHash64(snap.state.captureId.lowercased()) {
            return .failure(.missingCaptureReference)
        }
        if snap.cab.on && snap.cab.name.isEmpty {
            return .failure(.missingCabReference)
        }
        var warnings: [String] = []
        var unreadSlots: [Slot] = []
        var bypassedUnreadSlots: [Slot] = []
        let effectsJSON: OrderedJSON
        switch buildEffects(snap, warnings: &warnings, unreadSlots: &unreadSlots, bypassedUnreadSlots: &bypassedUnreadSlots) {
        case .failure(let err):
            return .failure(err)
        case .success(let fx):
            effectsJSON = fx
        }
        let root = buildObject(snap, effects: effectsJSON, warnings: &warnings)
        let json = OrderedJSON.render(root) + "\n"
        let data = Data(json.utf8)
        let checked = NanoPresetChecker.shared.check(data)
        if !checked.ok {
            let detail = checked.errors.map { ($0.path.isEmpty ? "" : "\($0.path): ") + $0.message }.joined(separator: " ")
            return .failure(.invalidOutput(detail))
        }
        return .success(PresetExportOutput(
            json: json,
            data: data,
            warnings: warnings,
            unreadSlots: unreadSlots,
            bypassedUnreadSlots: bypassedUnreadSlots
        ))
    }

    public static func exportJSON(_ snap: PresetExportSnapshot) throws -> String {
        try export(snap).get().json
    }

    public static func exportData(_ snap: PresetExportSnapshot) throws -> Data {
        try export(snap).get().data
    }

    private static func buildObject(_ snap: PresetExportSnapshot, effects: OrderedJSON, warnings: inout [String]) -> OrderedJSON {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        iso.timeZone = TimeZone(secondsFromGMT: 0)

        let origin = OrderedJSON.object([
            ("app", .string("Nano Cortex Editor")),
            ("appVersion", snap.appVersion.map(OrderedJSON.string) ?? .null),
            ("firmware", snap.state.firmware.map(OrderedJSON.string) ?? .null),
            ("exportedAt", .string(iso.string(from: snap.exportedAt))),
        ])

        let safeName = sanitizedPresetName(snap.presetName, index: snap.state.presetIndex)
        let tempoClamped = Tempo.clamp(snap.tempo)
        let tempoRounded = (tempoClamped * 10).rounded() / 10

        let presetFields: [(String, OrderedJSON)] = [
            ("name", .string(safeName)),
            ("tempo", .object([
                ("value", .number(tempoRounded)),
                ("unit", .string("BPM")),
            ])),
            ("gate", buildGate(snap.state, includeRaw: snap.includeRaw, warnings: &warnings)),
            ("amp", buildAmp(snap.state, includeRaw: snap.includeRaw)),
            ("capture", buildCapture(snap)),
            ("cab", buildCab(snap, warnings: &warnings)),
            ("effects", effects),
        ] + (snap.expression.map { [("expression", buildExpression($0))] } ?? []) + [
            ("incomplete", .array([.string("irPhase"), .string("usbMidiOut")])),
        ]

        var metaFields: [(String, OrderedJSON)] = []
        if let author = snap.metaAuthor?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
            metaFields.append(("author", .string(author)))
        }
        if let desc = snap.metaDescription?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            metaFields.append(("description", .string(desc)))
        }

        var rootFields: [(String, OrderedJSON)] = [
            ("format", .string("nano-preset")),
            ("formatVersion", .string(NanoPresetChecker.version)),
            ("origin", origin),
            ("preset", .object(presetFields)),
        ]
        if !metaFields.isEmpty {
            rootFields.append(("meta", .object(metaFields)))
        }
        return .object(rootFields)
    }

    private static func sanitizedPresetName(_ name: String, index: Int) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Preset \(index + 1)" }
        if trimmed.utf8.count <= 64 { return trimmed }
        var out = ""
        for ch in trimmed {
            if (out + String(ch)).utf8.count > 64 { break }
            out.append(ch)
        }
        return out.isEmpty ? "Preset \(index + 1)" : out
    }

    private static func buildGate(_ st: StateDump, includeRaw: Bool, warnings: inout [String]) -> OrderedJSON {
        let reduction: OrderedJSON
        if let f = st.gate.value {
            let exactRaw = Double(f) * 255.0
            let roundedRaw = max(0, min(255, Int(exactRaw.rounded())))
            if abs(exactRaw - Double(roundedRaw)) > 0.01 {
                warnings.append("Gate reduction (raw \(String(format: "%.1f", exactRaw))) lies between two whole steps and was rounded to raw \(roundedRaw) in the exported file.")
            }
            if roundedRaw >= 108 && roundedRaw <= 208 {
                var fields: [(String, OrderedJSON)] = [
                    ("value", .int(roundedRaw - 108)),
                    ("unit", .string("%")),
                ]
                if includeRaw { fields.append(("raw", .int(roundedRaw))) }
                reduction = .object(fields)
            } else {
                // Out-of-range raw gate has no percentage value, so raw is always preserved.
                reduction = .object([
                    ("value", .null),
                    ("raw", .int(roundedRaw)),
                ])
            }
        } else {
            warnings.append("Gate reduction was not reported by the pedal; exported 0% without a raw device value.")
            reduction = .object([
                ("value", .int(0)),
                ("unit", .string("%")),
            ])
        }
        return .object([
            ("on", .bool(st.gateOn)),
            ("reduction", reduction),
        ])
    }

    private static func buildAmp(_ st: StateDump, includeRaw: Bool) -> OrderedJSON {
        func knob(_ raw: Int) -> OrderedJSON {
            let r = max(0, min(255, raw))
            let val = FXParams.roundToStep(Double(r) / 25.5, 0.1)
            var fields: [(String, OrderedJSON)] = [("value", .number(val))]
            if includeRaw { fields.append(("raw", .int(r))) }
            return .object(fields)
        }
        return .object([
            ("gain", knob(st.gain)),
            ("bass", knob(st.bass)),
            ("mid", knob(st.mid)),
            ("treble", knob(st.treble)),
            ("level", knob(st.level)),
        ])
    }

    private static func buildCapture(_ snap: PresetExportSnapshot) -> OrderedJSON {
        let st = snap.state
        let rawVol = max(0, min(255, st.captureVolumeRaw))
        let volDb = FXParams.roundToStep(Capture.rawToDb(rawVol), 0.1)

        let rawHash = st.captureId.lowercased()
        let validHash: String? = isValidHash64(rawHash) ? rawHash : nil
        let name: String? = st.captureName.isEmpty ? nil : st.captureName

        var source = "unknown"
        var cloudId: String? = nil
        var author: String? = snap.captureAuthor?.isEmpty == false ? snap.captureAuthor : nil
        var hash: String? = validHash

        if let cid = snap.captureCloudId?.lowercased(), isValidUUID(cid) {
            source = "cloud"
            cloudId = cid
        }
        if let lib = snap.library {
            let matchFactory = lib.factoryCaptures.first { item in
                (hash != nil && item.hash.lowercased() == hash) || (name != nil && item.name == name)
            }
            let matchUser = lib.userCaptures.first { item in
                (hash != nil && item.hash.lowercased() == hash) || (name != nil && item.name == name)
            }
            if let f = matchFactory {
                if source == "unknown" { source = "factory" }
                if hash == nil, isValidHash64(f.hash.lowercased()) { hash = f.hash.lowercased() }
                if author == nil, !f.author.isEmpty { author = f.author }
            } else if let u = matchUser {
                if hash == nil, isValidHash64(u.hash.lowercased()) { hash = u.hash.lowercased() }
                if author == nil, !u.author.isEmpty { author = u.author }
                if source == "unknown" {
                    if let cid = CaptureText.cloudId(u.description)?.lowercased(), isValidUUID(cid) {
                        source = "cloud"
                        cloudId = cid
                    } else {
                        source = "pedal"
                    }
                }
            }
        }

        // Enforce schema invariant: cloudId iff source == "cloud".
        if source == "cloud" && cloudId == nil { source = "unknown" }
        if source != "cloud" { cloudId = nil }

        let slotHint: Int? = st.captureSlot.flatMap { (1...25).contains($0) ? $0 : nil }

        var volFields: [(String, OrderedJSON)] = [
            ("value", .number(volDb)),
            ("unit", .string("dB")),
        ]
        if snap.includeRaw { volFields.append(("raw", .int(rawVol))) }

        return .object([
            ("on", .bool(st.captureOn)),
            ("source", .string(source)),
            ("name", name.map(OrderedJSON.string) ?? .null),
            ("hash", hash.map(OrderedJSON.string) ?? .null),
            ("cloudId", cloudId.map(OrderedJSON.string) ?? .null),
            ("author", author.map(OrderedJSON.string) ?? .null),
            ("slotHint", slotHint.map(OrderedJSON.int) ?? .null),
            ("fromLibrary", .bool(st.captureFromLibrary)),
            ("volume", .object(volFields)),
        ])
    }

    private static func buildCab(_ snap: PresetExportSnapshot, warnings: inout [String]) -> OrderedJSON {
        let c = snap.cab
        let name: String? = c.name.isEmpty ? nil : c.name

        var source = "unknown"
        if let lib = snap.library, let name {
            if lib.factoryIRs.contains(where: { $0.name == name }) {
                source = "factory"
            } else if lib.userIRs.contains(where: { $0.name == name }) {
                source = "pedal"
            }
        }
        if source == "unknown", snap.state.cabMicAndPosition != nil {
            source = "factory"
        }

        let isFactory = (source == "factory")
        let mic: String? = isFactory ? (c.mic?.isEmpty == false ? c.mic : snap.state.cabMicAndPosition?.mic) : nil
        let pos: Int? = isFactory ? (c.position ?? snap.state.cabMicAndPosition?.position).flatMap { (1...6).contains($0) ? $0 : nil } : nil

        let levelObj: OrderedJSON
        let hpfObj: OrderedJSON
        let lpfObj: OrderedJSON
        var extraFields: [(String, OrderedJSON)] = []
        if c.toneKnown {
            let levelNorm = sig9(Cab.levelDbToNormalized(c.levelDb))
            let hpfNorm = sig9(Cab.highPassToNormalized(c.highPassHz))
            let lpfNorm = sig9(Cab.lowPassToNormalized(c.lowPassHz))
            var levelFields: [(String, OrderedJSON)] = [
                ("value", .number(FXParams.roundToStep(Cab.levelNormalizedToDb(levelNorm), 0.1))),
                ("unit", .string("dB")),
            ]
            var hpfFields: [(String, OrderedJSON)] = [
                ("value", .number(Cab.normalizedToHighPass(hpfNorm))),
                ("unit", .string("Hz")),
            ]
            var lpfFields: [(String, OrderedJSON)] = [
                ("value", .number(Cab.normalizedToLowPass(lpfNorm))),
                ("unit", .string("Hz")),
            ]
            if snap.includeRaw {
                levelFields.append(("raw", .number(levelNorm)))
                hpfFields.append(("raw", .number(hpfNorm)))
                lpfFields.append(("raw", .number(lpfNorm)))
            }
            levelObj = .object(levelFields)
            hpfObj = .object(hpfFields)
            lpfObj = .object(lpfFields)
        } else {
            // Reachable when cab is bypassed (`!c.on`), or in backup mode when cab plays straight from the library;
            // mark `x-toneUnread: true` (valid `x-` extension per FORMAT.md) so reimporting never overwrites stored cab tone.
            let reason = !c.on ? "Cab is bypassed" : "Cab is loaded straight from the library"
            warnings.append("\(reason) so the pedal did not report its level and filters; marked unread so reimporting will not overwrite stored cab tone.")
            levelObj = .object([("value", .int(0)), ("unit", .string("dB"))])
            hpfObj = .object([("value", .int(20)), ("unit", .string("Hz"))])
            lpfObj = .object([("value", .int(20000)), ("unit", .string("Hz"))])
            extraFields.append(("x-toneUnread", .bool(true)))
        }

        let slotHint: Int? = (!c.fromLibrary && (1...5).contains(c.slot)) ? c.slot : nil

        return .object([
            ("on", .bool(c.on)),
            ("source", .string(source)),
            ("name", name.map(OrderedJSON.string) ?? .null),
            ("cloudId", .null),
            ("slotHint", slotHint.map(OrderedJSON.int) ?? .null),
            ("fromLibrary", .bool(c.fromLibrary)),
            ("mic", mic.map(OrderedJSON.string) ?? .null),
            ("position", pos.map(OrderedJSON.int) ?? .null),
            ("level", levelObj),
            ("highPass", hpfObj),
            ("lowPass", lpfObj),
        ] + extraFields)
    }

    private static func buildEffects(
        _ snap: PresetExportSnapshot,
        warnings: inout [String],
        unreadSlots: inout [Slot],
        bypassedUnreadSlots: inout [Slot]
    ) -> Result<OrderedJSON, PresetExportFailure> {
        let presetIndex = snap.state.presetIndex
        var entries: [(String, OrderedJSON)] = []
        for slot in Slot.allCases {
            guard let block = snap.blocks[slot] else {
                entries.append((slot.rawValue, .null))
                continue
            }
            if let model = block.model, let idBytes = model.id, let (idNum, _) = Varint.read(idBytes, at: 0) {
                let idInt = Int(idNum)
                if model.params.isEmpty || block.valuesKnown(preset: presetIndex) {
                    var paramEntries: [(String, OrderedJSON)] = []
                    for (i, p) in model.params.enumerated() {
                        let val = i < block.values.count ? block.values[i] : p.defaultValue
                        let raw = sig9(Double(block.float(at: i) ?? FXParams.normalized(val, meta: p.meta)))   // the pedal’s own float while it has not been changed
                        switch p.meta {
                        case .options(let opts)?:
                            let idx = max(0, min(opts.count - 1, Int(val.rounded())))
                            var fields: [(String, OrderedJSON)] = [("value", .string(opts[idx]))]
                            if snap.includeRaw { fields.append(("raw", .number(raw))) }
                            paramEntries.append((p.name, .object(fields)))
                        case .range(_, _, let step, let unit, _, _, _)?:
                            let rounded = FXParams.roundToStep(val, step > 0 ? step : 0.1)
                            var fields: [(String, OrderedJSON)] = [("value", .number(rounded))]
                            if !unit.isEmpty { fields.append(("unit", .string(unit))) }
                            if snap.includeRaw { fields.append(("raw", .number(raw))) }
                            paramEntries.append((p.name, .object(fields)))
                        case nil:
                            var fields: [(String, OrderedJSON)] = [("value", .number(FXParams.roundToStep(val, 0.1)))]
                            if snap.includeRaw { fields.append(("raw", .number(raw))) }
                            paramEntries.append((p.name, .object(fields)))
                        }
                    }
                    entries.append((slot.rawValue, .object([
                        ("model", .string(model.name)),
                        ("id", .int(idInt)),
                        ("on", .bool(block.on)),
                        ("params", .object(paramEntries)),
                    ])))
                } else if block.on {
                    if snap.backupMode {
                        unreadSlots.append(slot)
                        warnings.append("Active effect “\(model.name)” (\(slot.rawValue)) did not report its parameter values; marked unread.")
                        entries.append((slot.rawValue, .object([
                            ("model", .string(model.name)),
                            ("id", .int(idInt)),
                            ("on", .bool(true)),
                            ("unread", .bool(true)),
                        ])))
                    } else {
                        // Active effect without live-read values: refuse lossy export rather than fabricating defaults or mislabeling it off.
                        return .failure(.unreadActiveEffect(slot: slot, name: model.name))
                    }
                } else {
                    // Values not read live (bypassed effect): mark unread and omit params; never query off effects.
                    unreadSlots.append(slot)
                    bypassedUnreadSlots.append(slot)
                    entries.append((slot.rawValue, .object([
                        ("model", .string(model.name)),
                        ("id", .int(idInt)),
                        ("on", .bool(false)),
                        ("unread", .bool(true)),
                    ])))
                }
            } else if let unknownHex = block.unknownId {
                guard let bytes = hexBytes(unknownHex),
                      let (idNum, _) = Varint.read(bytes, at: 0),
                      idNum >= 1, idNum <= 2_147_483_647 else {
                    return .failure(.undecodableEffect(slot: slot, rawId: unknownHex))
                }
                unreadSlots.append(slot)
                if !block.on {
                    bypassedUnreadSlots.append(slot)
                } else {
                    warnings.append("Unknown newer-firmware effect (id \(idNum)) in \(slot.rawValue) is active (on) and its values could not be read.")
                }
                entries.append((slot.rawValue, .object([
                    ("model", .null),
                    ("id", .int(Int(idNum))),
                    ("on", .bool(block.on)),
                    ("unread", .bool(true)),
                ])))
            } else {
                entries.append((slot.rawValue, .null))
            }
        }
        return .success(.object(entries))
    }

    private static func buildExpression(_ exp: ExpressionAssignments) -> OrderedJSON {
        var sweeps: [(String, OrderedJSON)] = []
        for target in ExpressionAssignments.RangeTarget.allCases {
            guard let r = exp.ranges[target] else { continue }
            let key = target == .level ? "captureVolume" : target.key
            sweeps.append((key, .object([
                ("heel", .object([("raw", .int(max(0, min(255, r.min))))])),
                ("toe", .object([("raw", .int(max(0, min(255, r.max))))])),
                ("inverted", .bool(r.inverted)),
            ])))
        }
        var switches: [(String, OrderedJSON)] = []
        for target in ExpressionAssignments.BypassTarget.allCases {
            guard let b = exp.bypasses[target] else { continue }
            let obj: OrderedJSON
            switch b {
            case .heelToe(let inv, let ms):
                obj = .object([
                    ("mode", .string("heelToe")),
                    ("delayMs", .int(max(0, min(2000, ms)))),
                    ("inverted", .bool(inv)),
                ])
            case .toggle(let inv, let latch):
                obj = .object([
                    ("mode", .string("switch")),
                    ("inverted", .bool(inv)),
                    ("latch", .bool(latch)),
                ])
            case .stop(let ms):
                obj = .object([
                    ("mode", .string("stop")),
                    ("delayMs", .int(max(0, min(2000, ms)))),
                ])
            }
            switches.append((target.key, obj))
        }
        return .object([
            ("sweeps", .object(sweeps)),
            ("switches", .object(switches)),
        ])
    }

    /// Rounds a 0–1 value to 9 significant digits (FORMAT.md: keeps 32-bit floats exact).
    public static func sig9(_ value: Double) -> Double {
        let clamped = max(0, min(1, value))
        if clamped == 0 { return 0 }
        if clamped == 1 { return 1 }
        let formatted = String(format: "%.9g", clamped)
        return Double(formatted) ?? clamped
    }

    private static func isValidHash64(_ s: String) -> Bool {
        s.count == 64 && s.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    private static func isValidUUID(_ s: String) -> Bool {
        guard s.count == 36 else { return false }
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return parts.allSatisfy { p in p.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) } }
    }

    private static func hexBytes(_ hex: String) -> [UInt8]? {
        guard hex.count % 2 == 0, !hex.isEmpty else { return nil }
        var out: [UInt8] = []
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        return out
    }
}

// MARK: - Ordered JSON renderer (exact human-readable key order matching Electron)

enum OrderedJSON: Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case number(Double)
    case string(String)
    case array([OrderedJSON])
    case object([(String, OrderedJSON)])

    static func render(_ value: OrderedJSON, indent: Int = 0) -> String {
        let pad = String(repeating: "  ", count: indent)
        let innerPad = String(repeating: "  ", count: indent + 1)
        switch value {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let n): return String(n)
        case .number(let d):
            guard d.isFinite else { return "null" }
            let clean = d == 0 ? 0.0 : d   // avoid "-0"
            if clean == clean.rounded(), abs(clean) < 1e15 {
                return String(Int64(clean))
            }
            return String(clean)
        case .string(let s): return escapeString(s)
        case .array(let items):
            if items.isEmpty { return "[]" }
            let body = items.map { "\(innerPad)\(render($0, indent: indent + 1))" }.joined(separator: ",\n")
            return "[\n\(body)\n\(pad)]"
        case .object(let pairs):
            if pairs.isEmpty { return "{}" }
            let body = pairs.map { "\(innerPad)\(escapeString($0.0)): \(render($0.1, indent: indent + 1))" }.joined(separator: ",\n")
            return "{\n\(body)\n\(pad)}"
        }
    }

    private static func escapeString(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }
}

// MARK: - Import Planner

public struct PresetImportEnvironment: Sendable {
    public var captureSlotNames: [String]
    public var cabSlotNames: [String]
    public var library: Library?
    public var currentCabMic: String?
    public var currentCabPosition: Int?
    public var firmware: String?
    public var tempoIsGlobal: Bool
    public var externalMidiClock: Bool

    public init(
        captureSlotNames: [String],
        cabSlotNames: [String],
        library: Library? = nil,
        currentCabMic: String? = nil,
        currentCabPosition: Int? = nil,
        firmware: String? = nil,
        tempoIsGlobal: Bool = false,
        externalMidiClock: Bool = false
    ) {
        self.captureSlotNames = captureSlotNames
        self.cabSlotNames = cabSlotNames
        self.library = library
        self.currentCabMic = currentCabMic
        self.currentCabPosition = currentCabPosition
        self.firmware = firmware
        self.tempoIsGlobal = tempoIsGlobal
        self.externalMidiClock = externalMidiClock
    }
}

public struct PresetImportOptions: Equatable, Sendable {
    public enum MissingReferencePolicy: String, Equatable, Sendable {
        case keep
        case bypass
    }

    public var missingCapture: MissingReferencePolicy
    public var missingCab: MissingReferencePolicy
    public var applyExpression: Bool

    public init(
        missingCapture: MissingReferencePolicy = .keep,
        missingCab: MissingReferencePolicy = .keep,
        applyExpression: Bool = true
    ) {
        self.missingCapture = missingCapture
        self.missingCab = missingCab
        self.applyExpression = applyExpression
    }
}

public struct PresetImportPlan: Equatable, Sendable {
    public enum CaptureAction: Equatable, Sendable {
        case bypass
        case selectSlot(slot: Int, name: String)
        case missing(name: String, hash: String?, inLibrary: Bool, source: String)
    }

    public enum CabAction: Equatable, Sendable {
        case bypass
        case selectSlot(slot: Int, name: String, mic: String?, position: Int?, isFactory: Bool)
        case missing(name: String, inLibrary: Bool, source: String)
    }

    public enum EffectAction: Equatable, Sendable {
        case empty
        case skipNewer(id: Int)
        case apply(model: ModelDef, on: Bool, unread: Bool, wireFloats: [Float], uiValues: [Double])
    }

    public var presetName: String
    public var tempoBpm: Double
    public var applyTempo: Bool
    public var gateOn: Bool
    public var gateReductionRaw: Int
    public var ampRaw: [AmpKnob: Int]
    public var capture: CaptureAction
    public var captureMatchedBy: String
    public var missingCapturePolicy: PresetImportOptions.MissingReferencePolicy
    public var captureVolumeRaw: Int
    public var cab: CabAction
    public var cabMicDiffers: Bool
    public var missingCabPolicy: PresetImportOptions.MissingReferencePolicy
    /// False when the file doesn't know the cab's level and filters: the three values below are then placeholders, never to be sent.
    public var applyCabTone: Bool
    public var cabLevelNorm: Float
    public var cabHighPassNorm: Float
    public var cabLowPassNorm: Float
    public var effects: [Slot: EffectAction]
    public var expression: ExpressionAssignments?
    public var hasExpressionInPreset: Bool
    public var warnings: [String]
    public var unapplied: [String]
}

public enum PresetImportPlanResult: Equatable, Sendable {
    case valid(PresetImportPlan)
    case invalid(summary: String, errors: [PresetFormatFinding])
}

public enum PresetImportPlanner {
    public static func plan(
        data: Data,
        environment env: PresetImportEnvironment,
        options: PresetImportOptions = .init(),
        checker: NanoPresetChecker = .shared
    ) -> PresetImportPlanResult {
        plan(checked: checker.check(data), environment: env, options: options, effects: checker.effects)
    }

    /// Builds an import plan from an already-validated `PresetFormatCheckResult`
    /// without re-parsing or re-validating raw JSON (keeps main-actor planning free of JSON parsing).
    public static func plan(
        checked: PresetFormatCheckResult,
        environment env: PresetImportEnvironment,
        options: PresetImportOptions = .init(),
        effects effectRegistry: PresetEffectTable = NanoPresetChecker.shared.effects
    ) -> PresetImportPlanResult {
        guard checked.ok else {
            let first = checked.errors.first?.message ?? "The file is not a valid preset."
            let extra = checked.errors.count > 1 ? " (\(checked.errors.count) problems in total.)" : ""
            return .invalid(summary: first + extra, errors: checked.errors)
        }
        guard checked.kind == .preset, let root = checked.data, let p = root["preset"] else {
            let msg = checked.kind == .backup
                ? "This file is a whole-pedal backup (nano-backup), not a single preset (nano-preset)."
                : "This file is not a nano-preset file."
            return .invalid(summary: msg, errors: [PresetFormatFinding(code: "format.unknown", path: "format", message: msg)])
        }

        var warnings = checked.warnings.map(\.message)
        var unapplied: [String] = []

        let presetName = p["name"]?.stringValue ?? "Imported Preset"

        // Tempo
        let rawTempo = p["tempo"]?["value"]?.numberValue ?? Tempo.defaultBPM
        let tempo23 = Tempo23.applies(firmware: env.firmware)
        let tempoRange = tempo23 ? Tempo23.range : Tempo.range
        let clampedTempo = min(tempoRange.upperBound, max(tempoRange.lowerBound, rawTempo))
        let tempoBpm = tempo23 ? ((clampedTempo * 10).rounded() / 10) : clampedTempo.rounded()
        var applyTempo = true
        if env.externalMidiClock {
            applyTempo = false
            let msg = "Tempo (\(Tempo23.format(rawTempo)) BPM) was not applied because the pedal is following an external MIDI clock."
            warnings.append(msg)
            unapplied.append(msg)
        } else if tempo23 && env.tempoIsGlobal {
            warnings.append("The pedal is in Global tempo mode; setting tempo to \(Tempo23.format(tempoBpm)) BPM updates the global tempo.")
        } else if abs(clampedTempo - rawTempo) > 0.05 {
            warnings.append("Tempo \(Tempo23.format(rawTempo)) BPM was clamped to \(Tempo23.format(tempoBpm)) BPM for this firmware.")
        }

        // Gate
        let gateOn = p["gate"]?["on"]?.boolValue ?? false
        let gateReductionRaw: Int = {
            let g = p["gate"]?["reduction"]
            if let r = g?["raw"]?.intValue { return max(0, min(255, r)) }
            let pct = Int((g?["value"]?.numberValue ?? 0).rounded())
            return max(0, min(255, pct + 108))
        }()

        // Amp
        var ampRaw: [AmpKnob: Int] = [:]
        for knob in AmpKnob.allCases {
            let k = p["amp"]?[knob.rawValue]
            if let r = k?["raw"]?.intValue {
                ampRaw[knob] = max(0, min(255, r))
            } else {
                let v = k?["value"]?.numberValue ?? 5.0
                ampRaw[knob] = max(0, min(255, Int((v * 25.5).rounded())))
            }
        }

        // Capture volume
        let captureVolumeRaw: Int = {
            let vol = p["capture"]?["volume"]
            if let r = vol?["raw"]?.intValue { return max(0, min(255, r)) }
            let db = vol?["value"]?.numberValue ?? 0.0
            return max(0, min(255, Capture.dbToRaw(db)))
        }()

        // Capture reference resolution (hash first, then exact name; slotHint tie-breaker only, NEVER blind)
        let (captureAction, captureMatchedBy) = resolveCapture(
            p["capture"] ?? .null,
            env: env,
            missingPolicy: options.missingCapture,
            warnings: &warnings,
            unapplied: &unapplied
        )

        // Cab reference resolution (exact name; slotHint tie-breaker only, NEVER blind; keeps mic + position)
        let (cabAction, cabMicDiffers) = resolveCab(
            p["cab"] ?? .null,
            env: env,
            missingPolicy: options.missingCab,
            warnings: &warnings,
            unapplied: &unapplied
        )
        // Unread: nothing may be sent or compared, whether the cab is on, off or missing.
        let applyCabTone = !cabToneIsUnread(p["cab"])
        if !applyCabTone {
            let detail = "Cab level and filters were unread in the file, so the pedal’s own values were kept."
            warnings.append(detail)
            unapplied.append(detail)
        }

        let cabLevelNorm: Float = {
            let v = p["cab"]?["level"]
            if let r = v?["raw"]?.numberValue { return Float(max(0, min(1, r))) }
            return Float(Cab.levelDbToNormalized(v?["value"]?.numberValue ?? 0.0))
        }()
        let cabHighPassNorm: Float = {
            let v = p["cab"]?["highPass"]
            if let r = v?["raw"]?.numberValue { return Float(max(0, min(1, r))) }
            return Float(Cab.highPassToNormalized(v?["value"]?.numberValue ?? 20.0))
        }()
        let cabLowPassNorm: Float = {
            let v = p["cab"]?["lowPass"]
            if let r = v?["raw"]?.numberValue { return Float(max(0, min(1, r))) }
            return Float(Cab.lowPassToNormalized(v?["value"]?.numberValue ?? 20000.0))
        }()

        // Effects (all 5 slots, including switched-off effects)
        var effects: [Slot: PresetImportPlan.EffectAction] = [:]
        for slot in Slot.allCases {
            guard let fx = p["effects"]?[slot.rawValue], fx != .null else {
                effects[slot] = .empty
                continue
            }
            let effEntry = fx["model"]?.stringValue.flatMap { effectRegistry.byName[$0] }
                ?? fx["id"]?.intValue.flatMap { effectRegistry.byId[$0] }
            guard let effEntry else {
                let idInt = fx["id"]?.intValue ?? 0
                effects[slot] = .skipNewer(id: idInt)
                unapplied.append("\(slot.title): unknown effect id \(idInt) was left untouched.")
                continue
            }
            let idBytes = Varint.encode(UInt64(effEntry.id))
            let idHex = idBytes.map { String(format: "%02X", $0) }.joined()
            guard let model = Models.byId(idHex, in: slot.rawValue)
                ?? Models.list(for: slot.rawValue).first(where: { $0.name == effEntry.name }) else {
                effects[slot] = .skipNewer(id: effEntry.id)
                unapplied.append("\(slot.title): “\(effEntry.name)” is not supported in this slot and was left untouched.")
                continue
            }

            let on = fx["on"]?.boolValue ?? false
            let unread = fx["unread"]?.boolValue == true
            let paramsObj = fx["params"]?.objectValue ?? [:]

            var wireFloats = model.defaultWireFloats
            var uiValues = model.params.map(\.defaultValue)

            if !unread {
                for (uiIdx, paramDef) in model.params.enumerated() {
                    guard let pVal = paramsObj[paramDef.name] else { continue }
                    let norm: Float
                    if let raw = pVal["raw"]?.numberValue {
                        norm = Float(max(0, min(1, raw)))
                    } else if let val = pVal["value"], val != .null {
                        switch paramDef.meta {
                        case .options(let opts)?:
                            if let s = val.stringValue, let idx = opts.firstIndex(of: s) {
                                norm = opts.count > 1 ? Float(idx) / Float(opts.count - 1) : 0
                            } else {
                                norm = FXParams.normalized(paramDef.defaultValue, meta: paramDef.meta)
                            }
                        default:
                            norm = FXParams.normalized(val.numberValue ?? paramDef.defaultValue, meta: paramDef.meta)
                        }
                    } else {
                        norm = FXParams.normalized(paramDef.defaultValue, meta: paramDef.meta)
                    }
                    if paramDef.wireIndex < wireFloats.count {
                        wireFloats[paramDef.wireIndex] = norm
                    }
                    uiValues[uiIdx] = FXParams.value(Double(norm), meta: paramDef.meta)
                }
            }
            effects[slot] = .apply(model: model, on: on, unread: unread, wireFloats: wireFloats, uiValues: uiValues)
        }

        // Expression (nil / omitted -> leave alone; or skipped when options.applyExpression is false)
        let parsedExpression = parseExpression(p["expression"])
        let hasExpressionInPreset = parsedExpression != nil
        let expression: ExpressionAssignments?
        if let parsedExpression {
            if options.applyExpression {
                expression = parsedExpression
            } else {
                expression = nil
                unapplied.append("Expression assignments were not applied (apply_expression is off).")
            }
        } else {
            expression = nil
        }

        return .valid(PresetImportPlan(
            presetName: presetName,
            tempoBpm: tempoBpm,
            applyTempo: applyTempo,
            gateOn: gateOn,
            gateReductionRaw: gateReductionRaw,
            ampRaw: ampRaw,
            capture: captureAction,
            captureMatchedBy: captureMatchedBy,
            missingCapturePolicy: options.missingCapture,
            captureVolumeRaw: captureVolumeRaw,
            cab: cabAction,
            cabMicDiffers: cabMicDiffers,
            missingCabPolicy: options.missingCab,
            applyCabTone: applyCabTone,
            cabLevelNorm: cabLevelNorm,
            cabHighPassNorm: cabHighPassNorm,
            cabLowPassNorm: cabLowPassNorm,
            effects: effects,
            expression: expression,
            hasExpressionInPreset: hasExpressionInPreset,
            warnings: warnings,
            unapplied: unapplied
        ))
    }

    private static func resolveCapture(
        _ cap: JSONValue,
        env: PresetImportEnvironment,
        missingPolicy: PresetImportOptions.MissingReferencePolicy,
        warnings: inout [String],
        unapplied: inout [String]
    ) -> (PresetImportPlan.CaptureAction, String) {
        guard cap["on"]?.boolValue == true else { return (.bypass, "none") }
        let name = cap["name"]?.stringValue ?? ""
        let hash = cap["hash"]?.stringValue?.lowercased()
        let source = cap["source"]?.stringValue ?? "unknown"
        let slotHint = cap["slotHint"]?.intValue

        // 1. If we have a hash and library, find the canonical name matching that hash first.
        var hashMatchedNames: Set<String> = []
        var inLibrary = false
        if let lib = env.library {
            let allLib = lib.factoryCaptures + lib.userCaptures
            if let hash {
                let hits = allLib.filter { $0.hash.lowercased() == hash }
                if !hits.isEmpty {
                    inLibrary = true
                    hashMatchedNames.formUnion(hits.map(\.name))
                }
            }
            if !name.isEmpty, allLib.contains(where: { $0.name == name }) {
                inLibrary = true
            }
        }

        // Search slots by hash-matched name first, then exact name (slotHint is only a tie-breaker among matches).
        let slotRange = env.captureSlotNames.prefix(25)
        func pickSlot(matching predicate: (String) -> Bool) -> Int? {
            let matches = slotRange.enumerated().compactMap { idx, slotName in
                (!slotName.isEmpty && predicate(slotName)) ? (idx + 1) : nil
            }
            if let hint = slotHint, matches.contains(hint) { return hint }
            return matches.first
        }

        if !hashMatchedNames.isEmpty, let slot = pickSlot(matching: { hashMatchedNames.contains($0) }) {
            return (.selectSlot(slot: slot, name: env.captureSlotNames[slot - 1]), "hash")
        }
        if !name.isEmpty, let slot = pickSlot(matching: { $0 == name }) {
            return (.selectSlot(slot: slot, name: env.captureSlotNames[slot - 1]), "name")
        }

        let label = name.isEmpty ? (hash.map { String($0.prefix(12)) } ?? "unnamed capture") : "“\(name)”"
        let actionTail = missingPolicy == .bypass ? "Capture was switched off." : "The current capture was kept."
        let detail = inLibrary
            ? "Capture \(label) is in the pedal’s library but not loaded into any capture slot. \(actionTail)"
            : "Capture \(label) is not on this pedal. \(actionTail)"
        warnings.append(detail)
        unapplied.append(detail)
        return (.missing(name: name, hash: hash, inLibrary: inLibrary, source: source), "none")
    }

    /// The file doesn't know the cab's level and filters: marked `x-toneUnread` (its values are placeholders), or one is missing.
    private static func cabToneIsUnread(_ cab: JSONValue?) -> Bool {
        if cab?["x-toneUnread"]?.boolValue == true { return true }
        return ["level", "highPass", "lowPass"].contains { key in
            cab?[key]?["raw"]?.numberValue == nil && cab?[key]?["value"]?.numberValue == nil
        }
    }

    private static func resolveCab(
        _ cab: JSONValue,
        env: PresetImportEnvironment,
        missingPolicy: PresetImportOptions.MissingReferencePolicy,
        warnings: inout [String],
        unapplied: inout [String]
    ) -> (PresetImportPlan.CabAction, Bool) {
        guard cab["on"]?.boolValue == true else { return (.bypass, false) }
        let name = cab["name"]?.stringValue ?? ""
        let source = cab["source"]?.stringValue ?? "unknown"
        let slotHint = cab["slotHint"]?.intValue
        let mic = cab["mic"]?.stringValue
        let position = cab["position"]?.intValue

        var inLibrary = false
        var isFactory = (source == "factory")
        if let lib = env.library, !name.isEmpty {
            if lib.factoryIRs.contains(where: { $0.name == name }) {
                inLibrary = true
                isFactory = true
            } else if lib.userIRs.contains(where: { $0.name == name }) {
                inLibrary = true
                isFactory = false
            }
        }
        if !isFactory, source == "unknown", mic != nil || position != nil {
            isFactory = true
        }

        let slotRange = env.cabSlotNames.prefix(5)
        let matches = slotRange.enumerated().compactMap { idx, slotName in
            (!slotName.isEmpty && slotName == name) ? (idx + 1) : nil
        }
        if let slot = (slotHint.flatMap { matches.contains($0) ? $0 : nil } ?? matches.first) {
            let micDiffers: Bool
            if isFactory && (mic != nil || position != nil) {
                let mDiff = mic != nil && env.currentCabMic != nil && mic != env.currentCabMic
                let pDiff = position != nil && env.currentCabPosition != nil && position != env.currentCabPosition
                micDiffers = mDiff || pDiff
            } else {
                micDiffers = false
            }
            return (.selectSlot(
                slot: slot,
                name: env.cabSlotNames[slot - 1],
                mic: isFactory ? mic : nil,
                position: isFactory ? position : nil,
                isFactory: isFactory
            ), micDiffers)
        }

        let label = name.isEmpty ? "unnamed cab" : "“\(name)”"
        let actionTail = missingPolicy == .bypass ? "Cab / IR was switched off." : "The current cab was kept."
        let detail = inLibrary
            ? "Cab/IR \(label) is in the pedal’s library but not loaded into any cab slot. \(actionTail)"
            : "Cab/IR \(label) is not on this pedal. \(actionTail)"
        warnings.append(detail)
        unapplied.append(detail)
        return (.missing(name: name, inLibrary: inLibrary, source: source), false)
    }

    private static func parseExpression(_ value: JSONValue?) -> ExpressionAssignments? {
        guard let value, value != .null, case .object = value else { return nil }
        var out = ExpressionAssignments()
        if let sweeps = value["sweeps"]?.objectValue {
            for (k, v) in sweeps {
                let target: ExpressionAssignments.RangeTarget? = (k == "captureVolume")
                    ? .level
                    : ExpressionAssignments.RangeTarget.allCases.first { $0.key == k }
                guard let target else { continue }
                let heel = v["heel"]?["raw"]?.intValue ?? 0
                let toe = v["toe"]?["raw"]?.intValue ?? 255
                let inverted = v["inverted"]?.boolValue ?? false
                out.ranges[target] = ExpressionAssignments.Range(inverted: inverted, min: heel, max: toe)
            }
        }
        if let switches = value["switches"]?.objectValue {
            for (k, v) in switches {
                guard let target = ExpressionAssignments.BypassTarget.allCases.first(where: { $0.key == k }) else { continue }
                let mode = v["mode"]?.stringValue ?? "heelToe"
                let inverted = v["inverted"]?.boolValue ?? false
                let delayMs = v["delayMs"]?.intValue ?? 600
                let latch = v["latch"]?.boolValue ?? false
                switch mode {
                case "heelToe": out.bypasses[target] = .heelToe(inverted: inverted, delayMs: delayMs)
                case "switch": out.bypasses[target] = .toggle(inverted: inverted, latch: latch)
                case "stop": out.bypasses[target] = .stop(delayMs: delayMs)
                default: break
                }
            }
        }
        return out
    }
}

// MARK: - Read-back Verification

public struct PresetImportMismatch: Equatable, Sendable {
    public let field: String
    public let expected: String
    public let actual: String
    public init(field: String, expected: String, actual: String) {
        self.field = field; self.expected = expected; self.actual = actual
    }
    public var description: String { "\(field): expected \(expected), pedal reported \(actual)." }
}

public struct PresetImportReadback: Sendable {
    public var state: StateDump
    public var cab: CabSettings?
    /// Live-read parameter floats (wire order) ONLY for effects that are ON.
    public var activeFXWireFloats: [Slot: [Float]]
    public var tempo: Double
    public var expression: ExpressionAssignments?

    public init(
        state: StateDump,
        cab: CabSettings?,
        activeFXWireFloats: [Slot: [Float]],
        tempo: Double,
        expression: ExpressionAssignments?
    ) {
        self.state = state
        self.cab = cab
        self.activeFXWireFloats = activeFXWireFloats
        self.tempo = tempo
        self.expression = expression
    }
}

public struct PresetImportVerificationResult: Equatable, Sendable {
    public let mismatches: [PresetImportMismatch]
    public let unverified: [String]
    /// True read-back verification gaps (excluding intentionally skipped shared cab-slot mic changes).
    public let unverifiedReadbacks: [String]
    public let notes: [String]
    public init(
        mismatches: [PresetImportMismatch],
        unverified: [String],
        unverifiedReadbacks: [String]? = nil,
        notes: [String] = []
    ) {
        self.mismatches = mismatches
        self.unverified = unverified
        self.unverifiedReadbacks = unverifiedReadbacks ?? unverified
        self.notes = notes
    }
}

public enum PresetImportVerification {
    public static func compare(plan: PresetImportPlan, actual: PresetImportReadback) -> [PresetImportMismatch] {
        verify(plan: plan, actual: actual, verifyCabMic: true).mismatches
    }

    /// Compares fresh read-back replies from the pedal against `plan`.
    /// - `verifyCabMic`: when `false` (live-edit import that never silently mutates shared cab slots),
    ///   differences in factory cab mic/position are reported in `unverified` as unapplied shared-slot settings
    ///   rather than unexpected write mismatches.
    public static func verify(
        plan: PresetImportPlan,
        actual: PresetImportReadback,
        verifyCabMic: Bool = true
    ) -> PresetImportVerificationResult {
        var out: [PresetImportMismatch] = []
        var unverified: [String] = []
        var unverifiedReadbacks: [String] = []
        var notes: [String] = []
        let st = actual.state

        func addReadbackGap(_ msg: String) {
            unverified.append(msg)
            unverifiedReadbacks.append(msg)
        }

        // Amp knobs (raw 0–255 exact)
        let actualAmp: [AmpKnob: Int] = [.gain: st.gain, .level: st.level, .bass: st.bass, .mid: st.mid, .treble: st.treble]
        for knob in AmpKnob.allCases {
            if let exp = plan.ampRaw[knob], let got = actualAmp[knob], exp != got {
                out.append(PresetImportMismatch(field: "Amp \(knob.rawValue)", expected: "raw \(exp)", actual: "raw \(got)"))
            }
        }

        // Capture volume
        if st.captureVolumeRaw != plan.captureVolumeRaw {
            out.append(PresetImportMismatch(field: "Capture volume", expected: "raw \(plan.captureVolumeRaw)", actual: "raw \(st.captureVolumeRaw)"))
        }

        // Capture selection
        switch plan.capture {
        case .bypass:
            if st.captureOn {
                out.append(PresetImportMismatch(field: "Capture", expected: "off", actual: "on (slot \(st.captureSlot.map(String.init) ?? "library"))"))
            }
        case .selectSlot(let slot, let name):
            if !st.captureOn || st.captureSlot != slot {
                out.append(PresetImportMismatch(field: "Capture", expected: "slot \(slot) (\(name))", actual: st.captureOn ? "slot \(st.captureSlot.map(String.init) ?? "library") (\(st.captureName))" : "off"))
            }
        case .missing:
            if plan.missingCapturePolicy == .bypass && st.captureOn {
                out.append(PresetImportMismatch(field: "Capture", expected: "off", actual: "on (slot \(st.captureSlot.map(String.init) ?? "library"))"))
            }
        }

        // Gate
        if st.gateOn != plan.gateOn {
            out.append(PresetImportMismatch(field: "Gate", expected: plan.gateOn ? "on" : "off", actual: st.gateOn ? "on" : "off"))
        }
        if let f = st.gate.value {
            let gotRaw = Int((Double(f) * 255).rounded())
            if abs(gotRaw - plan.gateReductionRaw) > 1 {
                out.append(PresetImportMismatch(field: "Gate reduction", expected: "raw \(plan.gateReductionRaw)", actual: "raw \(gotRaw)"))
            }
        } else {
            addReadbackGap("Gate reduction could not be verified from the pedal read-back (expected raw \(plan.gateReductionRaw)).")
        }

        // Cab selection, mic/position, and tone
        switch plan.cab {
        case .bypass:
            if st.cabOn {
                out.append(PresetImportMismatch(field: "Cab", expected: "off", actual: "on (slot \(st.cabSlot))"))
            } else if plan.applyCabTone {
                if let c = actual.cab {
                    let expLevel = Cab.levelNormalizedToDb(Double(plan.cabLevelNorm))
                    let expHPF = Cab.normalizedToHighPass(Double(plan.cabHighPassNorm))
                    let expLPF = Cab.normalizedToLowPass(Double(plan.cabLowPassNorm))
                    if abs(c.levelDb - expLevel) > 0.25 {
                        out.append(PresetImportMismatch(field: "Cab level", expected: String(format: "%.1f dB", expLevel), actual: String(format: "%.1f dB", c.levelDb)))
                    }
                    if abs(c.highPassHz - expHPF) > 2.0 {
                        out.append(PresetImportMismatch(field: "Cab high pass", expected: "\(Int(expHPF.rounded())) Hz", actual: "\(Int(c.highPassHz.rounded())) Hz"))
                    }
                    if abs(c.lowPassHz - expLPF) > 25.0 {
                        out.append(PresetImportMismatch(field: "Cab low pass", expected: "\(Int(expLPF.rounded())) Hz", actual: "\(Int(c.lowPassHz.rounded())) Hz"))
                    }
                } else {
                    addReadbackGap("Bypassed cab tone (level, high pass, low pass) was sent, but the pedal does not report cab tone while the cab is off, so it could not be verified.")
                }
            }
        case .selectSlot(let slot, let name, let mic, let position, let isFactory):
            if !st.cabOn || st.cabSlot != slot {
                out.append(PresetImportMismatch(field: "Cab", expected: "slot \(slot) (\(name))", actual: st.cabOn ? "slot \(st.cabSlot) (\(st.irShortName))" : "off"))
            } else {
                if isFactory {
                    let gotMic = actual.cab?.mic ?? st.cabMicAndPosition?.mic
                    let gotPos = actual.cab?.position ?? st.cabMicAndPosition?.position
                    if let mic, gotMic == nil {
                        addReadbackGap("Cab slot \(slot) (“\(name)”): the pedal did not report its microphone, so “\(mic)” could not be confirmed.")
                    }
                    if let position, gotPos == nil {
                        addReadbackGap("Cab slot \(slot) (“\(name)”): the pedal did not report its mic position, so position \(position) could not be confirmed.")
                    }
                    let micDiffers = mic != nil && gotMic != nil && mic != gotMic
                    let posDiffers = position != nil && gotPos != nil && position != gotPos
                    if verifyCabMic {
                        if micDiffers, let mic, let gotMic {
                            out.append(PresetImportMismatch(field: "Cab microphone", expected: mic, actual: gotMic))
                        }
                        if posDiffers, let position, let gotPos {
                            out.append(PresetImportMismatch(field: "Cab position", expected: "\(position)", actual: "\(gotPos)"))
                        }
                    } else if micDiffers || posDiffers {
                        let want = [mic, position.map { "pos \($0)" }].compactMap { $0 }.joined(separator: " ")
                        let current = [gotMic, gotPos.map { "pos \($0)" }].compactMap { $0 }.joined(separator: " ")
                        unverified.append("Cab slot \(slot) (“\(name)”) mic/position stayed \(current) instead of \(want): on the pedal, mic and position are shared across every preset using that cab slot and are not changed automatically during live-edit import.")
                    }
                }
                if !plan.applyCabTone {
                    // Unread in the file: nothing was sent, so there is nothing to compare.
                } else if let c = actual.cab {
                    let expLevel = Cab.levelNormalizedToDb(Double(plan.cabLevelNorm))
                    let expHPF = Cab.normalizedToHighPass(Double(plan.cabHighPassNorm))
                    let expLPF = Cab.normalizedToLowPass(Double(plan.cabLowPassNorm))
                    if abs(c.levelDb - expLevel) > 0.25 {
                        out.append(PresetImportMismatch(field: "Cab level", expected: String(format: "%.1f dB", expLevel), actual: String(format: "%.1f dB", c.levelDb)))
                    }
                    if abs(c.highPassHz - expHPF) > 2.0 {
                        out.append(PresetImportMismatch(field: "Cab high pass", expected: "\(Int(expHPF.rounded())) Hz", actual: "\(Int(c.highPassHz.rounded())) Hz"))
                    }
                    if abs(c.lowPassHz - expLPF) > 25.0 {
                        out.append(PresetImportMismatch(field: "Cab low pass", expected: "\(Int(expLPF.rounded())) Hz", actual: "\(Int(c.lowPassHz.rounded())) Hz"))
                    }
                } else {
                    addReadbackGap("Cab/IR tone (level, filters, mic) could not be read back from the pedal to confirm.")
                }
            }
        case .missing:
            if plan.missingCabPolicy == .bypass && st.cabOn {
                out.append(PresetImportMismatch(field: "Cab", expected: "off", actual: "on (slot \(st.cabSlot))"))
            }
        }

        // Tempo
        if plan.applyTempo, abs(actual.tempo - plan.tempoBpm) > 0.2 {
            out.append(PresetImportMismatch(field: "Tempo", expected: "\(Tempo23.format(plan.tempoBpm)) BPM", actual: "\(Tempo23.format(actual.tempo)) BPM"))
        }

        // Effects (verify model + on/off for ALL slots; verify fresh params ONLY for ON effects — never expect readback for bypassed effects)
        for slot in Slot.allCases {
            guard let action = plan.effects[slot] else { continue }
            let got = st.fx[slot.rawValue]
            switch action {
            case .empty:
                if got?.on == true {
                    out.append(PresetImportMismatch(field: slot.title, expected: "off (empty)", actual: "on"))
                } else if let hex = got?.modelIdHex {
                    let modelName = Models.byId(hex, in: slot.rawValue)?.name ?? "0x\(hex)"
                    notes.append("\(slot.title) was switched off, but the pedal keeps “\(modelName)” installed in the bypassed slot because Nano Cortex firmware cannot clear an effect slot to empty.")
                }
            case .skipNewer:
                break
            case .apply(let model, let on, let unread, let expWire, _):
                if got?.on != on {
                    out.append(PresetImportMismatch(field: "\(slot.title) state", expected: on ? "on" : "off", actual: (got?.on == true) ? "on" : "off"))
                }
                if let expHex = model.idHex, got?.modelIdHex != expHex {
                    let gotName = got?.modelIdHex.flatMap { Models.byId($0, in: slot.rawValue)?.name } ?? (got?.modelIdHex ?? "none")
                    out.append(PresetImportMismatch(field: "\(slot.title) model", expected: model.name, actual: gotName))
                }
                if on, !unread, !model.params.isEmpty {
                    if let gotWire = actual.activeFXWireFloats[slot] {
                        for p in model.params where p.wireIndex < expWire.count {
                            guard p.wireIndex < gotWire.count else {
                                addReadbackGap("\(slot.title) (“\(model.name)”) \(p.name): pedal returned a truncated parameter reply (\(gotWire.count) of \(model.params.count) values), so this parameter could not be confirmed.")
                                continue
                            }
                            let diff = abs(expWire[p.wireIndex] - gotWire[p.wireIndex])
                            if diff > 0.015 {
                                let expVal = FXParams.value(Double(expWire[p.wireIndex]), meta: p.meta)
                                let gotVal = FXParams.value(Double(gotWire[p.wireIndex]), meta: p.meta)
                                out.append(PresetImportMismatch(field: "\(slot.title) \(p.name)", expected: formatParam(expVal, p.meta), actual: formatParam(gotVal, p.meta)))
                            }
                        }
                    } else {
                        addReadbackGap("\(slot.title) (“\(model.name)”): parameters could not be read back from the pedal to confirm.")
                    }
                }
            }
        }

        // Expression
        if let exp = plan.expression {
            if let got = actual.expression {
                if exp != got {
                    out.append(PresetImportMismatch(field: "Expression assignments", expected: "\(exp.count) assignments", actual: "\(got.count) assignments"))
                }
            } else {
                addReadbackGap("Expression pedal assignments could not be read back from the pedal to confirm.")
            }
        }

        return PresetImportVerificationResult(
            mismatches: out,
            unverified: unverified,
            unverifiedReadbacks: unverifiedReadbacks,
            notes: notes
        )
    }

    private static func formatParam(_ v: Double, _ meta: ParamMeta?) -> String {
        switch meta {
        case .options(let opts)?:
            let idx = max(0, min(opts.count - 1, Int(v.rounded())))
            return opts[idx]
        case .range(_, _, _, let unit, let dec, _, _)?:
            let d = dec ?? 1
            let num = d == 0 ? String(Int(v.rounded())) : String(format: "%.\(d)f", v)
            return unit.isEmpty ? num : "\(num) \(unit)"
        case nil:
            return String(format: "%.1f", v)
        }
    }
}
