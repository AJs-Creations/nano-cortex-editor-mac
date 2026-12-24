// Shared preset / backup format validator (format/FORMAT.md, format/errors.json).
// Ports pro/preset-format.js from nano-cortex-editor so both editors agree on every
// case in format/tests/cases.json and hostile-input checks.
//
// Three steps, each only when the previous step found no error:
//   1. File (size, UTF-8, depth <= 32, JSON syntax, duplicate/long keys, finite numbers,
//      no lone surrogates, format, formatVersion)
//   2. Schema (types, required, enum, minimum/maximum, maxLength, pattern, maxItems,
//      items, properties, additionalProperties, $ref, unknown field warnings)
//   3. Meaning (effects, slots, parameters, units, ranges, options, raw vs value,
//      references, WAV paths, preset names, backup completeness/statuses/slots)

import Foundation

public enum NanoPresetFileKind: String, Equatable, Sendable {
    case preset
    case backup
}

public struct PresetFormatCheckResult: Equatable, Sendable {
    public let ok: Bool
    public let kind: NanoPresetFileKind?
    public let data: JSONValue?
    public let errors: [PresetFormatFinding]
    public let warnings: [PresetFormatFinding]
}

public struct PresetEffectTable: Sendable {
    public struct Param: Sendable {
        public enum Curve: Sendable {
            case linear
            case power(Double)
            case reversePower(Double)
        }
        public let name: String
        public let wireIndex: Int
        public let unit: String
        public let min: Double?
        public let max: Double?
        public let step: Double
        public let options: [String]?
        public let defaultValue: JSONValue
        public let curve: Curve
    }
    public struct Effect: Sendable {
        public let name: String
        public let id: Int
        public let slots: [String]
        public let aliases: [String]
        public let params: [Param]
    }
    public let effects: [Effect]
    public let byId: [Int: Effect]
    public let byName: [String: Effect]

    public init(json: JSONValue) throws {
        guard let list = json["effects"]?.arrayValue else {
            throw NSError(domain: "NanoPresetFormat", code: 1, userInfo: [NSLocalizedDescriptionKey: "effects.json missing effects array"])
        }
        var parsed: [Effect] = []
        var idMap: [Int: Effect] = [:]
        var nameMap: [String: Effect] = [:]
        for item in list {
            guard let name = item["name"]?.stringValue,
                  let id = item["id"]?.intValue,
                  let slotsArr = item["slots"]?.arrayValue else { continue }
            let slots = slotsArr.compactMap(\.stringValue)
            let aliases = item["aliases"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let paramsArr = item["params"]?.arrayValue ?? []
            var params: [Param] = []
            for p in paramsArr {
                guard let pName = p["name"]?.stringValue else { continue }
                let wireIndex = p["wireIndex"]?.intValue ?? params.count
                let unit = p["unit"]?.stringValue ?? ""
                let options = p["options"]?.arrayValue?.compactMap(\.stringValue)
                let minVal = p["min"]?.numberValue
                let maxVal = p["max"]?.numberValue
                let step = p["step"]?.numberValue ?? 0.1
                let def = p["default"] ?? .number(0)
                let curve: Param.Curve
                if let c = p["curve"]?.objectValue {
                    if let pw = c["power"]?.numberValue { curve = .power(pw) }
                    else if let rp = c["reversePower"]?.numberValue { curve = .reversePower(rp) }
                    else { curve = .linear }
                } else {
                    curve = .linear
                }
                params.append(Param(
                    name: pName, wireIndex: wireIndex, unit: unit,
                    min: minVal, max: maxVal, step: step,
                    options: options, defaultValue: def, curve: curve
                ))
            }
            let eff = Effect(name: name, id: id, slots: slots, aliases: aliases, params: params)
            parsed.append(eff)
            idMap[id] = eff
            nameMap[name] = eff
            for alias in aliases { nameMap[alias] = eff }
        }
        self.effects = parsed
        self.byId = idMap
        self.byName = nameMap
    }
}

public final class NanoPresetChecker: Sendable {
    /// What every written file says, also one made from a `1.0-draft.1` or a later `1.x` file.
    public static let version = "1.0"
    /// What editors wrote before `1.0`. It means the same and is read without a warning (FORMAT.md, "Versions").
    static let legacyVersion = "1.0-draft.1"
    /// Every `1.x`. Not `$` at the end: NSRegularExpression also lets that match before a last line break ("1.0\n").
    private static let readableVersion = try! NSRegularExpression(pattern: #"^1\.(0|[1-9][0-9]*)(?![\s\S])"#)

    static func readsVersion(_ version: String) -> Bool {
        version == legacyVersion
            || readableVersion.firstMatch(in: version, range: NSRange(version.startIndex..., in: version)) != nil
    }

    /// `document` with the current version, for writing. Only for a document that passed the check as it came: checked
    /// after this, a later `1.x` would lose its `format.newer` warning.
    static func asCurrentVersion(_ document: JSONValue) -> JSONValue {
        guard case .object(var root) = document else { return document }
        root["formatVersion"] = .string(version)
        return .object(root)
    }

    public static let maxBytesPreset = 256 * 1024
    public static let maxBytesBackup = 4 * 1024 * 1024
    public static let maxFindings = 1000
    public static let slots = ["pre1", "pre2", "post1", "post2", "post3"]
    public static let keywords: Set<String> = [
        "type", "enum", "minimum", "maximum", "maxLength", "pattern",
        "maxItems", "items", "properties", "required", "additionalProperties", "$ref"
    ]

    public let presetSchema: JSONValue
    public let backupSchema: JSONValue
    public let effects: PresetEffectTable

    /// Loads the bundled copy of `format/{preset.schema.json,backup.schema.json,effects.json}` from NanoCore.
    public static let shared: NanoPresetChecker = {
        do {
            return try NanoPresetChecker()
        } catch {
            fatalError("NanoCore bundled format files missing or invalid: \(error)")
        }
    }()

    public convenience init() throws {
        guard let presetURL = Bundle.module.url(forResource: "preset.schema", withExtension: "json", subdirectory: "format"),
              let backupURL = Bundle.module.url(forResource: "backup.schema", withExtension: "json", subdirectory: "format"),
              let effectsURL = Bundle.module.url(forResource: "effects", withExtension: "json", subdirectory: "format") else {
            throw NSError(domain: "NanoPresetFormat", code: 2, userInfo: [NSLocalizedDescriptionKey: "Bundled format resources not found."])
        }
        try self.init(
            presetSchemaData: Data(contentsOf: presetURL),
            backupSchemaData: Data(contentsOf: backupURL),
            effectsData: Data(contentsOf: effectsURL)
        )
    }

    public init(presetSchemaData: Data, backupSchemaData: Data, effectsData: Data) throws {
        self.presetSchema = try JSONValue.parse(presetSchemaData)
        self.backupSchema = try JSONValue.parse(backupSchemaData)
        self.effects = try PresetEffectTable(json: try JSONValue.parse(effectsData))
    }

    // MARK: - public check API

    public func check(_ text: String) -> PresetFormatCheckResult {
        check(Data(text.utf8))
    }

    public func check(_ data: Data) -> PresetFormatCheckResult {
        var errors: [PresetFormatFinding] = []
        var warnings: [PresetFormatFinding] = []

        func add(_ code: String, _ path: String, _ message: String) throws {
            if errors.count + warnings.count >= Self.maxFindings { throw PresetFormatStop.tooManyProblems }
            errors.append(PresetFormatFinding(code: code, path: path, message: message))
        }
        func warn(_ code: String, _ path: String, _ message: String) throws {
            if errors.count + warnings.count >= Self.maxFindings { throw PresetFormatStop.tooManyProblems }
            warnings.append(PresetFormatFinding(code: code, path: path, message: message))
        }

        var kind: NanoPresetFileKind?
        var parsedData: JSONValue?

        do {
            // Step 1: file
            if data.count > Self.maxBytesBackup {
                try add("file.tooLarge", "", "The file is larger than \(Self.maxBytesBackup / 1024) KB.")
            } else if let value = try PresetJSONScanner.parse(data: data, addError: add) {
                if case .object(let obj) = value,
                   let fmt = obj["format"]?.stringValue,
                   let k: NanoPresetFileKind = (fmt == "nano-preset" ? .preset : fmt == "nano-backup" ? .backup : nil) {
                    let limit = k == .preset ? Self.maxBytesPreset : Self.maxBytesBackup
                    if data.count > limit {
                        try add("file.tooLarge", "", "The file is larger than \(limit / 1024) KB.")
                    } else {
                        kind = k
                        parsedData = value
                        let ver = obj["formatVersion"]
                        if let text = ver?.stringValue, Self.readsVersion(text) {
                            if text != Self.version && text != Self.legacyVersion {
                                try warn("format.newer", "formatVersion", "The file has version \(PresetJSONScanner.short(text)) of the format; this editor knows \(Self.version) and ignores what is newer.")
                            }
                        } else {
                            let shown = ver.map { PresetJSONScanner.short($0.compact) } ?? "null"
                            try add("format.version", "formatVersion", "This editor reads version 1.x of the format, not \(shown).")
                        }
                    }
                } else {
                    try add("format.unknown", "format", "This is not a nano-preset or nano-backup file.")
                }
            }

            // Step 2: schema (only if step 1 had zero errors)
            if let kind, let parsedData, errors.isEmpty {
                let schema = kind == .preset ? presetSchema : backupSchema
                _ = try checkSchema(schema, doc: schema, value: parsedData, path: "", add: add, warn: warn)

                // Step 3: meaning (only if step 2 had zero errors)
                if errors.isEmpty {
                    switch kind {
                    case .preset:
                        if let presetObj = parsedData["preset"] {
                            try checkPreset(presetObj, path: "preset", add: add, warn: warn)
                        }
                    case .backup:
                        try checkBackup(parsedData, add: add, warn: warn)
                    }
                }
            }
        } catch PresetFormatStop.tooManyProblems {
            errors.append(PresetFormatFinding(
                code: "file.tooManyProblems",
                path: "",
                message: "The file has more than \(Self.maxFindings) problems; the check stopped there."
            ))
        } catch {
            errors.append(PresetFormatFinding(
                code: "file.notJson",
                path: "",
                message: "The file could not be checked: \(PresetJSONScanner.short(String(describing: error)))"
            ))
        }

        return PresetFormatCheckResult(
            ok: errors.isEmpty,
            kind: kind,
            data: parsedData,
            errors: errors,
            warnings: warnings
        )
    }

    // MARK: - Step 2: Schema

    @discardableResult
    private func checkSchema(
        _ schema: JSONValue,
        doc: JSONValue,
        value: JSONValue,
        path: String,
        add: (String, String, String) throws -> Void,
        warn: (String, String, String) throws -> Void
    ) throws -> Bool {
        guard case .object(let s) = schema else { return true }
        if let ref = s["$ref"]?.stringValue {
            let parts = ref.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let file = parts[0]
            let pointer = parts.count > 1 ? parts[1] : ""
            var beside = s
            beside.removeValue(forKey: "$ref")
            let targetDoc: JSONValue = file.isEmpty ? doc : (file == "preset.schema.json" ? presetSchema : backupSchema)
            let defName = pointer.replacingOccurrences(of: "/$defs/", with: "")
            let okBeside = try checkSchema(.object(beside), doc: doc, value: value, path: path, add: add, warn: warn)
            guard okBeside, let defSchema = targetDoc["$defs"]?[defName] else { return okBeside }
            return try checkSchema(defSchema, doc: targetDoc, value: value, path: path, add: add, warn: warn)
        }

        let name = path.isEmpty ? "The file" : path
        if let typeVal = s["type"] {
            let types: [String]
            if let one = typeVal.stringValue { types = [one] }
            else if let arr = typeVal.arrayValue { types = arr.compactMap(\.stringValue) }
            else { types = [] }
            if !types.isEmpty && !types.contains(where: { Self.matchesType($0, value) }) {
                let labels = types.map(Self.typeLabel).joined(separator: " or ")
                try add("schema.type", path, "\(name) must be \(labels).")
                return false
            }
        }

        if let enumVals = s["enum"]?.arrayValue {
            if !enumVals.contains(value) {
                let choices = enumVals.map(\.compact).joined(separator: ", ")
                try add("schema.enum", path, "\(name) must be one of \(choices).")
                return true
            }
        }

        if case .number(let num) = value {
            let minVal = s["minimum"]?.numberValue
            let maxVal = s["maximum"]?.numberValue
            if (minVal != nil && num < minVal!) || (maxVal != nil && num > maxVal!) {
                let rangeText = maxVal == nil ? "at least \(Self.formatNum(minVal!))" : "between \(Self.formatNum(minVal ?? 0)) and \(Self.formatNum(maxVal!))"
                try add("schema.range", path, "\(name) must be \(rangeText), not \(Self.formatNum(num)).")
            }
        }

        if case .string(let str) = value {
            if let maxLen = s["maxLength"]?.intValue, str.unicodeScalars.count > maxLen {
                try add("schema.length", path, "\(name) must have at most \(maxLen) characters.")
            }
            if let pattern = s["pattern"]?.stringValue {
                if !Self.matchesPattern(pattern, str) {
                    try add("schema.pattern", path, "\(name) is not in the expected format.")
                }
            }
        }

        if case .array(let arr) = value {
            if let maxItems = s["maxItems"]?.intValue, arr.count > maxItems {
                try add("schema.items", path, "\(name) may have at most \(maxItems) entries.")
            } else if let itemSchema = s["items"] {
                for (idx, item) in arr.enumerated() {
                    _ = try checkSchema(itemSchema, doc: doc, value: item, path: "\(path)[\(idx)]", add: add, warn: warn)
                }
            }
        }

        if case .object(let obj) = value {
            if let req = s["required"]?.arrayValue {
                for r in req.compactMap(\.stringValue) where obj[r] == nil {
                    let at = PresetJSONScanner.join(path, r)
                    try add("schema.required", at, "\(at) is missing.")
                }
            }
            let props = s["properties"]?.objectValue
            let addProps = s["additionalProperties"]
            // Sort keys for deterministic findings order.
            for k in obj.keys.sorted() {
                let at = PresetJSONScanner.join(path, k)
                if let pSchema = props?[k] {
                    _ = try checkSchema(pSchema, doc: doc, value: obj[k]!, path: at, add: add, warn: warn)
                } else if let addProps {
                    _ = try checkSchema(addProps, doc: doc, value: obj[k]!, path: at, add: add, warn: warn)
                } else if props != nil, !k.hasPrefix("x-") {
                    try warn("field.unknown", at, "\(at) is not a field this version of the format knows; it is ignored.")
                }
            }
        }
        return true
    }

    private static func matchesType(_ type: String, _ v: JSONValue) -> Bool {
        switch type {
        case "number":
            if case .number = v { return true }; return false
        case "integer":
            if case .number(let n) = v { return n.isFinite && n.rounded(.towardZero) == n }; return false
        case "string":
            if case .string = v { return true }; return false
        case "boolean":
            if case .bool = v { return true }; return false
        case "object":
            if case .object = v { return true }; return false
        case "array":
            if case .array = v { return true }; return false
        case "null":
            if case .null = v { return true }; return false
        default:
            return false
        }
    }

    private static func typeLabel(_ type: String) -> String {
        switch type {
        case "number": "a number"
        case "integer": "a whole number"
        case "string": "text"
        case "boolean": "true or false"
        case "object": "an object"
        case "array": "a list"
        case "null": "null"
        default: type
        }
    }

    /// JavaScript's `new RegExp(pattern).test(str)`: `$` matches only at the very end (never before a trailing `\n`).
    private static func matchesPattern(_ pattern: String, _ str: String) -> Bool {
        let anchored = pattern.hasSuffix("$") ? String(pattern.dropLast()) + "\\z" : pattern
        guard let re = try? NSRegularExpression(pattern: anchored) else { return false }
        let range = NSRange(str.startIndex..<str.endIndex, in: str)
        return re.firstMatch(in: str, range: range) != nil
    }

    private static func formatNum(_ n: Double) -> String {
        if n.isFinite, n == n.rounded(), abs(n) < 1e15 { return String(Int64(n)) }
        return String(n)
    }

    // MARK: - Step 3: Meaning

    public struct ControlSpec: Sendable {
        public let unit: String
        public let step: Double
        public let whole: Bool
        public let shown: @Sendable (Double) -> ControlShown
    }

    public enum ControlShown: Equatable, Sendable {
        case number(Double)
        case option(String)
        case unknown
    }

    public static let cabZeroDb = 0.66212219
    public static let cabLevelPower = 0.2841331
    public static let cabFilterPower = 1.68

    public static let controlKnob = ControlSpec(unit: "", step: 0.1, whole: true) { .number($0 / 25.5) }
    public static let controlVolume = ControlSpec(unit: "dB", step: 0.1, whole: true) { r in
        .number(r <= 128 ? (r / 128) * 24 - 24 : ((r - 128) / 127) * 12)
    }
    public static let controlGate = ControlSpec(unit: "%", step: 1, whole: true) { r in
        (r >= 108 && r <= 208) ? .number(r - 108) : .unknown
    }
    public static let controlCabLevel = ControlSpec(unit: "dB", step: 0.1, whole: false) { r in
        .number(r <= cabZeroDb ? pow(r / cabZeroDb, cabLevelPower) * 96 - 96 : ((r - cabZeroDb) / (1 - cabZeroDb)) * 12)
    }
    public static let controlCabHighPass = ControlSpec(unit: "Hz", step: 1, whole: false) { r in
        .number(20 + pow(r, cabFilterPower) * 780)
    }
    public static let controlCabLowPass = ControlSpec(unit: "Hz", step: 1, whole: false) { r in
        .number(1000 + pow(r, cabFilterPower) * 19000)
    }

    public static func shownParam(_ p: PresetEffectTable.Param, raw: Double) -> ControlShown {
        let clamped = max(0, min(1, raw))
        if let opts = p.options, !opts.isEmpty {
            let idx = max(0, min(opts.count - 1, Int(FXParams.jsRound(clamped * Double(opts.count - 1)))))
            return .option(opts[idx])
        }
        let share: Double
        switch p.curve {
        case .linear: share = clamped
        case .power(let pw): share = pow(clamped, pw)
        case .reversePower(let rp): share = 1 - pow(1 - clamped, rp)
        }
        let lo = p.min ?? 0, hi = p.max ?? 10
        return .number(lo + share * (hi - lo))
    }

    public static func sameNumber(spec: ControlSpec, raw: Double, value: JSONValue) -> Bool {
        let shown = spec.shown(raw)
        switch (shown, value) {
        case (.option(let s), .string(let v)):
            return s == v
        case (.number(let s), .number(let v)):
            let off = abs(s - v)
            if off <= spec.step * 0.5001 { return true }
            guard spec.whole else { return false }
            let rawInt = raw.rounded()
            for neighbor in [rawInt - 1, rawInt + 1] where neighbor >= 0 && neighbor <= 255 {
                if case .number(let ns) = spec.shown(neighbor), abs(ns - v) < off {
                    return false
                }
            }
            return true
        default:
            return false
        }
    }

    private static func isEmptyValue(_ v: JSONValue) -> Bool {
        let hasVal = v["value"] != nil && v["value"] != .null
        let hasRaw = v["raw"] != nil && v["raw"] != .null
        return !hasVal && !hasRaw
    }

    private func checkNumber(
        _ v: JSONValue,
        spec: ControlSpec,
        path: String,
        add: (String, String, String) throws -> Void,
        warn: (String, String, String) throws -> Void
    ) throws {
        let val = v["value"]
        let rawVal = v["raw"]
        let hasValue = val != nil && val != .null
        let hasRaw = rawVal != nil && rawVal != .null
        if !hasValue && !hasRaw {
            try add("value.missing", path, "\(path) needs a value, or the pedal’s raw value.")
            return
        }
        if hasValue || v["unit"] != nil {
            let unit = v["unit"]?.stringValue ?? ""
            if unit != spec.unit {
                let msg = spec.unit.isEmpty ? "\(path) has no unit." : "\(path) must have the unit “\(spec.unit)”."
                try add("value.unit", PresetJSONScanner.join(path, "unit"), msg)
            }
        }
        guard hasRaw, let raw = rawVal?.numberValue else { return }
        let shown = spec.shown(raw)
        if !hasValue {
            if shown == .unknown {
                try warn("value.rawOnly", path, "\(path) holds a device value (\(Self.formatNum(raw))) this format can’t show in \(spec.unit); it is kept as it is.")
            }
            return
        }
        if let val, !Self.sameNumber(spec: spec, raw: raw, value: val) {
            let shownText: String
            switch shown {
            case .unknown: shownText = "nothing known"
            case .option(let s): shownText = "“\(s)”"
            case .number(let n):
                let rounded = (n * 1000).rounded() / 1000
                shownText = Self.formatNum(rounded)
            }
            let valText = val.stringValue ?? val.numberValue.map(Self.formatNum) ?? val.compact
            try warn("value.mismatch", path, "\(path) says \(valText), but its raw value stands for \(shownText). The raw value counts; leave it out after changing the value.")
        }
    }

    private static func normalizeName(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func hint(names: [String], for name: String) -> String {
        let norm = normalizeName(name)
        if let hit = names.first(where: { normalizeName($0) == norm }) {
            return " Did you mean “\(hit)”?"
        }
        return ""
    }

    private static func quoteList(_ names: [String]) -> String {
        names.map { "“\(PresetJSONScanner.short($0))”" }.joined(separator: ", ")
    }

    private func checkEffect(
        _ fx: JSONValue,
        slot: String,
        path: String,
        add: (String, String, String) throws -> Void,
        warn: (String, String, String) throws -> Void
    ) throws {
        let modelStr = fx["model"]?.stringValue
        let idInt = fx["id"]?.intValue
        let named = modelStr != nil
        let numbered = idInt != nil
        let byModel = modelStr.flatMap { effects.byName[$0] }
        let byNumber = idInt.flatMap { effects.byId[$0] }

        if !named && !numbered {
            try add("effect.unknown", path, "\(path) names no effect: give model, or null for an empty slot.")
            return
        }
        let unread = fx["unread"]?.boolValue == true
        let hasParamsField = fx["params"] != nil
        let contradicts = unread && hasParamsField
        if contradicts {
            try add("effect.unread", PresetJSONScanner.join(path, "params"), "\(path) is marked unread, so it can’t have params.")
        }
        if byModel == nil && byNumber == nil {
            if let params = fx["params"]?.objectValue {
                for pName in params.keys.sorted() where Self.isEmptyValue(params[pName]!) {
                    try add("value.missing", "\(path).params.\(pName)", "\(path).params.\(pName) needs a value, or the pedal’s raw value.")
                }
            }
            if let idInt {
                try warn("effect.newer", path, "\(path) holds an effect this table doesn’t know (id \(idInt)), perhaps from newer firmware; an import leaves the slot alone.")
            } else if let modelStr {
                let allNames = Array(effects.byName.keys).sorted()
                try add("effect.unknown", PresetJSONScanner.join(path, "model"), "There is no effect “\(PresetJSONScanner.short(modelStr))”.\(Self.hint(names: allNames, for: modelStr))")
            }
            return
        }
        if let byModel, let byNumber, byModel.id != byNumber.id {
            try add("effect.mismatch", path, "\(path): “\(PresetJSONScanner.short(modelStr ?? ""))” is not the effect with the id \(idInt ?? 0).")
            return
        }
        guard let effect = byModel ?? byNumber else { return }
        if !effect.slots.contains(slot) {
            try add("effect.slot", path, "“\(effect.name)” can’t go into \(slot), only into \(effect.slots.joined(separator: ", ")).")
        }
        if unread {
            if !contradicts {
                try warn("effect.defaults", path, "\(path): the values of “\(effect.name)” were not read; an import uses its defaults.")
            }
            return
        }
        let params = fx["params"]?.objectValue ?? [:]
        let names = effect.params.map(\.name)
        for pName in params.keys.sorted() {
            let v = params[pName]!
            let at = "\(path).params.\(pName)"
            guard let p = effect.params.first(where: { $0.name == pName }) else {
                let h = Self.hint(names: names, for: pName)
                try add("param.unknown", at, "“\(effect.name)” has no parameter “\(pName)”.\(h.isEmpty ? " It has \(Self.quoteList(names))." : h)")
                continue
            }
            if let val = v["value"], val != .null {
                if let opts = p.options {
                    guard case .string(let s) = val else {
                        try add("param.type", PresetJSONScanner.join(at, "value"), "\(at) must be one of \(Self.quoteList(opts)).")
                        continue
                    }
                    if !opts.contains(s) {
                        try add("param.option", PresetJSONScanner.join(at, "value"), "\(at) must be one of \(Self.quoteList(opts)).")
                        continue
                    }
                } else {
                    guard case .number(let n) = val else {
                        try add("param.type", PresetJSONScanner.join(at, "value"), "\(at) must be a number.")
                        continue
                    }
                    if let lo = p.min, let hi = p.max, (n < lo || n > hi) {
                        let u = p.unit.isEmpty ? "" : " \(p.unit)"
                        try add("param.range", PresetJSONScanner.join(at, "value"), "\(at) must be between \(Self.formatNum(lo)) and \(Self.formatNum(hi))\(u), not \(Self.formatNum(n)).")
                        continue
                    }
                }
            }
            let spec = ControlSpec(unit: p.unit, step: p.step, whole: false) { Self.shownParam(p, raw: $0) }
            try checkNumber(v, spec: spec, path: at, add: add, warn: warn)
        }
        let missing = names.filter { params[$0] == nil }
        if !missing.isEmpty {
            try warn("effect.defaults", path, "\(path): \(Self.quoteList(missing)) of “\(effect.name)” left out; an import uses the defaults.")
        }
    }

    private func checkReference(
        _ r: JSONValue,
        path: String,
        add: (String, String, String) throws -> Void
    ) throws {
        let isCloud = r["source"]?.stringValue == "cloud"
        let hasCloudId = (r["cloudId"]?.stringValue?.isEmpty == false)
        if isCloud != hasCloudId {
            let msg = hasCloudId
                ? "\(path) has a Cortex Cloud id, so its source must be “cloud”."
                : "\(path) is said to be on Cortex Cloud but has no cloudId; use “unknown” when the id is not known."
            try add("reference.source", path, msg)
        }
    }

    private func checkCab(
        _ c: JSONValue,
        path: String,
        add: (String, String, String) throws -> Void
    ) throws {
        try checkReference(c, path: path, add: add)
        let source = c["source"]?.stringValue ?? ""
        let hasMic = (c["mic"]?.stringValue?.isEmpty == false)
        let hasPos = (c["position"]?.intValue != nil && c["position"]?.intValue != 0)
        if (source == "cloud" || source == "pedal") && (hasMic || hasPos) {
            try add("cab.mic", path, "Only a factory cab has a mic and a position.")
        }
        guard let wav = c["wav"], wav != .null else { return }
        if source != "cloud" {
            try add("cab.wav", PresetJSONScanner.join(path, "wav"), "Only an IR from Cortex Cloud can have a saved WAV.")
        }
        if let file = wav["file"]?.stringValue, !Self.isSafeWavPath(file) {
            try add("wav.path", PresetJSONScanner.join(path, "wav.file"), "\(path).wav.file must be the path of a .wav file inside this file’s own folder, such as “irs/Open Back.wav”.")
        }
    }

    /// Exact port of `safeWavPath` in pro/preset-format.js.
    public static func isSafeWavPath(_ file: String) -> Bool {
        guard file.lowercased().hasSuffix(".wav") else { return false }
        let parts = file.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty else { return false }
        for name in parts {
            if name.isEmpty || name == "." || name == ".." { return false }
            if name.hasPrefix(" ") || name.hasSuffix(" ") || name.hasSuffix(".") { return false }
            for scalar in name.unicodeScalars {
                let v = scalar.value
                if v <= 0x1F || v == 0x7F { return false }
                switch scalar {
                case "\\", ":", "<", ">", "\"", "|", "?", "*": return false
                default: break
                }
            }
            if isWindowsReservedDeviceName(name) { return false }
        }
        return true
    }

    /// Matches `/^(con|prn|aux|nul|conin\$|conout\$|clock\$|com[0-9¹²³]|lpt[0-9¹²³]) *(\.|$)/i`.
    private static func isWindowsReservedDeviceName(_ name: String) -> Bool {
        // Take everything before the first '.', strip trailing ASCII spaces, lowercase.
        let beforeDot = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? name
        var trimmed = beforeDot
        while trimmed.hasSuffix(" ") { trimmed.removeLast() }
        let lower = trimmed.lowercased()
        switch lower {
        case "con", "prn", "aux", "nul", "conin$", "conout$", "clock$":
            return true
        default:
            if (lower.hasPrefix("com") || lower.hasPrefix("lpt")), lower.count == 4 {
                let d = lower.last!
                if ("0"..."9").contains(d) || d == "¹" || d == "²" || d == "³" { return true }
            }
            return false
        }
    }

    private func checkPreset(
        _ p: JSONValue,
        path: String,
        add: (String, String, String) throws -> Void,
        warn: (String, String, String) throws -> Void
    ) throws {
        func at(_ k: String) -> String { "\(path).\(k)" }
        let name = p["name"]?.stringValue ?? ""
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || name.utf8.count > 64 {
            try add("name.length", at("name"), "A preset name must have 1 to 64 bytes.")
        } else if name.unicodeScalars.count < 4 {
            try warn("name.short", at("name"), "The editors save names of at least 4 characters; an import asks for a longer one.")
        }
        if let red = p["gate"]?["reduction"] {
            try checkNumber(red, spec: Self.controlGate, path: at("gate.reduction"), add: add, warn: warn)
        }
        for k in ["gain", "bass", "mid", "treble", "level"] {
            if let v = p["amp"]?[k] {
                try checkNumber(v, spec: Self.controlKnob, path: at("amp.\(k)"), add: add, warn: warn)
            }
        }
        if let vol = p["capture"]?["volume"] {
            try checkNumber(vol, spec: Self.controlVolume, path: at("capture.volume"), add: add, warn: warn)
        }
        if let lvl = p["cab"]?["level"] {
            try checkNumber(lvl, spec: Self.controlCabLevel, path: at("cab.level"), add: add, warn: warn)
        }
        if let hp = p["cab"]?["highPass"] {
            try checkNumber(hp, spec: Self.controlCabHighPass, path: at("cab.highPass"), add: add, warn: warn)
        }
        if let lp = p["cab"]?["lowPass"] {
            try checkNumber(lp, spec: Self.controlCabLowPass, path: at("cab.lowPass"), add: add, warn: warn)
        }
        if let cap = p["capture"] {
            try checkReference(cap, path: at("capture"), add: add)
            let capOn = cap["on"]?.boolValue == true
            let capHasName = cap["name"]?.stringValue?.isEmpty == false
            let capHasHash = cap["hash"]?.stringValue?.isEmpty == false
            if capOn && !capHasName && !capHasHash {
                try add("reference.missing", at("capture"), "The capture is on, so it needs a name or a hash.")
            }
        }
        if let cab = p["cab"] {
            try checkCab(cab, path: at("cab"), add: add)
            let cabOn = cab["on"]?.boolValue == true
            let cabHasName = cab["name"]?.stringValue?.isEmpty == false
            if cabOn && !cabHasName {
                try add("reference.missing", at("cab"), "The cab is on, so it needs a name.")
            }
        }
        for slot in Self.slots {
            if let fx = p["effects"]?[slot], fx != .null {
                try checkEffect(fx, slot: slot, path: at("effects.\(slot)"), add: add, warn: warn)
            }
        }
    }

    /// Returns human-readable descriptions of any values missing from a `preset` object for backup completeness.
    /// Switched-off effects marked `unread: true` are intentionally excluded (never query off effects via type 137).
    public func unreadReasons(for preset: JSONValue) -> [String] {
        notRead(preset)
    }

    private func notRead(_ p: JSONValue) -> [String] {
        var missing: [String] = []
        for slot in Self.slots {
            guard let fx = p["effects"]?[slot], fx != .null else { continue }
            // Switched-off effects marked unread:true count as ok (querying off effects via type-137 can crash a real pedal).
            if fx["on"]?.boolValue != true, fx["unread"]?.boolValue == true { continue }
            let eff = fx["model"]?.stringValue.flatMap { effects.byName[$0] } ?? fx["id"]?.intValue.flatMap { effects.byId[$0] }
            let params = fx["params"]?.objectValue ?? [:]
            let incomplete: Bool
            if let eff {
                incomplete = eff.params.contains { params[$0.name] == nil }
            } else {
                incomplete = params.isEmpty
            }
            if incomplete { missing.append("values of \(slot)") }
        }
        if p["cab"]?["on"]?.boolValue == true,
           p["cab"]?["source"]?.stringValue == "factory",
           !(p["cab"]?["mic"]?.stringValue?.isEmpty == false && (p["cab"]?["position"]?.intValue ?? 0) > 0) {
            missing.append("the cab’s mic or position")
        }
        if p["expression"] == nil || p["expression"] == .null {
            missing.append("the expression pedal’s assignments")
        }
        return missing
    }

    private func checkBackup(
        _ b: JSONValue,
        add: (String, String, String) throws -> Void,
        warn: (String, String, String) throws -> Void
    ) throws {
        let presets = b["presets"]?.arrayValue ?? []
        var seen = Set<Int>()
        for (i, entry) in presets.enumerated() {
            let path = "presets[\(i)]"
            let num = entry["number"]?.intValue ?? -1
            let status = entry["status"]?.stringValue ?? ""
            let preset = entry["preset"]
            let has = preset != nil && preset != .null
            if seen.contains(num) {
                try add("backup.number", "\(path).number", "Preset \(num) is there twice.")
            }
            seen.insert(num)
            let wants = status == "ok" || status == "partial"
            if wants != has {
                try add("backup.status", path, "Preset \(num) is marked \(status) but \(has ? "has contents." : "has no contents.")")
            } else if has, let preset {
                let missing = notRead(preset)
                if (!missing.isEmpty) != (status == "partial") {
                    let detail = missing.isEmpty ? "all of its values are there." : "these are missing: \(missing.joined(separator: ", "))."
                    try add("backup.status", path, "Preset \(num) is marked \(status), but \(detail)")
                }
            }
            if has, let preset {
                try checkPreset(preset, path: "\(path).preset", add: add, warn: warn)
            }
        }
        let whole = seen.count == 64 && presets.allSatisfy {
            let st = $0["status"]?.stringValue
            return st == "ok" || st == "empty"
        }
        if b["complete"]?.boolValue != whole {
            let msg = whole
                ? "All 64 presets are here, so complete must be true."
                : "Presets are missing or were not read whole, so complete must be false."
            try add("backup.complete", "complete", msg)
        }
        for kind in ["captureSlots", "cabSlots"] {
            var slots = Set<Int>()
            let arr = b["pedal"]?[kind]?.arrayValue ?? []
            for (i, s) in arr.enumerated() {
                let slotNum = s["slot"]?.intValue ?? -1
                if slots.contains(slotNum) {
                    try add("backup.slot", "pedal.\(kind)[\(i)].slot", "Slot \(slotNum) is there twice.")
                }
                slots.insert(slotNum)
                let p = "pedal.\(kind)[\(i)]"
                if kind == "cabSlots" { try checkCab(s, path: p, add: add) }
                else { try checkReference(s, path: p, add: add) }
            }
        }
    }
}
