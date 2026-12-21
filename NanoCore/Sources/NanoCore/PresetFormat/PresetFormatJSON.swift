// Iterative, non-recursive UTF-8 JSON parser and lexical checker for the shared
// nano-preset / nano-backup format (format/FORMAT.md §Checks step 1).
//
// Why not Foundation's JSONDecoder / JSONSerialization?
// Foundation silently drops duplicate keys, turns numbers like 1e400 into syntax
// errors or loses their path, and does not report lone surrogate escapes (\ud800)
// with the exact path that format/tests/cases.json requires. This small iterative
// parser enforces RFC 8259 syntax without recursion and collects exact lexical
// findings matching pro/preset-format.js.

import Foundation

public struct PresetFormatFinding: Equatable, Sendable {
    public let code: String
    public let path: String
    public let message: String
    public init(code: String, path: String, message: String) {
        self.code = code
        self.path = path
        self.message = message
    }
}

enum PresetFormatStop: Error {
    case tooManyProblems
}

enum PresetJSONScanner {
    static let maxDepth = 32
    static let maxKeyLength = 100

    static func join(_ path: String, _ key: String) -> String {
        path.isEmpty ? key : "\(path).\(key)"
    }

    static func short(_ text: String) -> String {
        text.count > 80 ? String(text.prefix(79)) + "…" : text
    }

    /// Scans bracket nesting outside strings BEFORE parsing, matching `tooDeep` in pro/preset-format.js.
    static func isTooDeep(_ bytes: [UInt8]) -> Bool {
        var depth = 0
        var inString = false
        var i = 0
        let n = bytes.count
        while i < n {
            let b = bytes[i]
            if inString {
                if b == 0x5C { // '\'
                    i += 2
                    continue
                }
                if b == 0x22 { // '"'
                    inString = false
                }
            } else {
                if b == 0x22 {
                    inString = true
                } else if b == 0x7B || b == 0x5B { // '{' or '['
                    depth += 1
                    if depth > maxDepth { return true }
                } else if b == 0x7D || b == 0x5D { // '}' or ']'
                    depth -= 1
                }
            }
            i += 1
        }
        return false
    }

    /// Validates strict UTF-8 (dropping an optional UTF-8 BOM), checks depth, parses RFC 8259 JSON
    /// iteratively, and records lexical problems (duplicate keys, long keys, infinite numbers,
    /// lone surrogates). Returns `nil` when a fatal step-1 error prevents returning a value.
    static func parse(
        data: Data,
        addError: (String, String, String) throws -> Void
    ) throws -> JSONValue? {
        var bytes = Array(data)
        // Strip UTF-8 BOM (EF BB BF), matching TextDecoder('utf-8', { fatal: true }).
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            bytes.removeFirst(3)
        }
        // Strict UTF-8 check: String(bytes:encoding:.utf8) rejects invalid byte sequences and UTF-8 surrogates.
        guard String(bytes: bytes, encoding: .utf8) != nil else {
            try addError("file.notJson", "", "The file is not valid UTF-8 JSON.")
            return nil
        }
        if isTooDeep(bytes) {
            try addError("file.tooDeep", "", "The file is nested more than \(maxDepth) levels deep.")
            return nil
        }

        // Parse JSON iteratively. Lexical findings are collected and emitted only if syntax is valid,
        // matching JS where JSON.parse runs before scanJson.
        var parser = IterativeParser(bytes: bytes)
        let result: (value: JSONValue, findings: [PresetFormatFinding])
        do {
            result = try parser.parse()
        } catch let err as SyntaxError {
            try addError("file.notJson", "", "The file is not valid JSON: \(short(err.message))")
            return nil
        }

        for f in result.findings {
            try addError(f.code, f.path, f.message)
        }
        return result.value
    }

    private struct SyntaxError: Error {
        let message: String
    }

    private struct IterativeParser {
        let bytes: [UInt8]
        var i: Int = 0
        var findings: [PresetFormatFinding] = []
        var stopLexicalScan = false

        private enum Container {
            case object(path: String, dict: [String: JSONValue], keys: Set<String>, pendingKey: String?)
            case array(path: String, items: [JSONValue])

            var path: String {
                switch self {
                case .object(let p, _, _, _): p
                case .array(let p, _): p
                }
            }
        }

        mutating func parse() throws -> (value: JSONValue, findings: [PresetFormatFinding]) {
            var stack: [Container] = []
            var root: JSONValue?

            func currentValuePath() -> String {
                guard let top = stack.last else { return "" }
                switch top {
                case .object(let p, _, _, let k): return PresetJSONScanner.join(p, k ?? "")
                case .array(let p, let items): return "\(p)[\(items.count)]"
                }
            }

            func attach(_ value: JSONValue) throws {
                if stack.isEmpty {
                    root = value
                    return
                }
                let last = stack.count - 1
                switch stack[last] {
                case .object(let p, var dict, let keys, let pendingKey):
                    guard let key = pendingKey else { throw SyntaxError(message: "Unexpected value in object.") }
                    dict[key] = value
                    stack[last] = .object(path: p, dict: dict, keys: keys, pendingKey: nil)
                case .array(let p, var items):
                    items.append(value)
                    stack[last] = .array(path: p, items: items)
                }
            }

            // State machine: expectingValue vs afterValue
            var expectingValue = true
            while true {
                skipWhitespace()
                if expectingValue {
                    guard i < bytes.count else { throw SyntaxError(message: "Unexpected end of JSON input.") }
                    let b = bytes[i]
                    switch b {
                    case 0x7B: // '{'
                        let p = currentValuePath()
                        i += 1
                        skipWhitespace()
                        if i < bytes.count, bytes[i] == 0x7D { // '{}'
                            i += 1
                            try attach(.object([:]))
                            expectingValue = false
                        } else {
                            stack.append(.object(path: p, dict: [:], keys: [], pendingKey: nil))
                            try readObjectKey(stack: &stack)
                            expectingValue = true
                        }
                    case 0x5B: // '['
                        let p = currentValuePath()
                        i += 1
                        skipWhitespace()
                        if i < bytes.count, bytes[i] == 0x5D { // '[]'
                            i += 1
                            try attach(.array([]))
                            expectingValue = false
                        } else {
                            stack.append(.array(path: p, items: []))
                            expectingValue = true
                        }
                    case 0x22: // '"'
                        let path = currentValuePath()
                        let (s, hasLoneSurrogate) = try readString()
                        if !stopLexicalScan, hasLoneSurrogate {
                            findings.append(PresetFormatFinding(
                                code: "file.text",
                                path: path,
                                message: "A text holds half of a surrogate pair (\\ud800–\\udfff on its own), which is no character."
                            ))
                        }
                        try attach(.string(s))
                        expectingValue = false
                    case 0x74: // 't' -> true
                        try expectLiteral([0x74, 0x72, 0x75, 0x65])
                        try attach(.bool(true))
                        expectingValue = false
                    case 0x66: // 'f' -> false
                        try expectLiteral([0x66, 0x61, 0x6C, 0x73, 0x65])
                        try attach(.bool(false))
                        expectingValue = false
                    case 0x6E: // 'n' -> null
                        try expectLiteral([0x6E, 0x75, 0x6C, 0x6C])
                        try attach(.null)
                        expectingValue = false
                    case 0x2D, 0x30...0x39: // '-' or '0'...'9'
                        let path = currentValuePath()
                        let (num, rawToken) = try readNumber()
                        if !stopLexicalScan, !num.isFinite {
                            findings.append(PresetFormatFinding(
                                code: "file.number",
                                path: path,
                                message: "The number \(PresetJSONScanner.short(rawToken)) is too large."
                            ))
                        }
                        try attach(.number(num))
                        expectingValue = false
                    default:
                        throw SyntaxError(message: "Unexpected character at byte \(i).")
                    }
                } else {
                    if stack.isEmpty {
                        guard i == bytes.count else { throw SyntaxError(message: "Unexpected trailing characters at byte \(i).") }
                        guard let root else { throw SyntaxError(message: "Empty JSON input.") }
                        return (root, findings)
                    }
                    guard i < bytes.count else { throw SyntaxError(message: "Unexpected end of JSON input.") }
                    let b = bytes[i]
                    switch stack[stack.count - 1] {
                    case .object(_, let dict, _, _):
                        if b == 0x2C { // ','
                            i += 1
                            try readObjectKey(stack: &stack)
                            expectingValue = true
                        } else if b == 0x7D { // '}'
                            i += 1
                            stack.removeLast()
                            try attach(.object(dict))
                            expectingValue = false
                        } else {
                            throw SyntaxError(message: "Expected ',' or '}' in object at byte \(i).")
                        }
                    case .array(_, let items):
                        if b == 0x2C { // ','
                            i += 1
                            expectingValue = true
                        } else if b == 0x5D { // ']'
                            i += 1
                            stack.removeLast()
                            try attach(.array(items))
                            expectingValue = false
                        } else {
                            throw SyntaxError(message: "Expected ',' or ']' in array at byte \(i).")
                        }
                    }
                }
            }
        }

        private mutating func readObjectKey(stack: inout [Container]) throws {
            skipWhitespace()
            guard i < bytes.count, bytes[i] == 0x22 else {
                throw SyntaxError(message: "Expected object property name at byte \(i).")
            }
            let (key, hasLoneSurrogate) = try readString()
            skipWhitespace()
            guard i < bytes.count, bytes[i] == 0x3A else { // ':'
                throw SyntaxError(message: "Expected ':' after property name at byte \(i).")
            }
            i += 1

            let last = stack.count - 1
            guard case .object(let p, let dict, var keys, _) = stack[last] else {
                throw SyntaxError(message: "Internal parser error.")
            }
            if !stopLexicalScan {
                if hasLoneSurrogate {
                    findings.append(PresetFormatFinding(
                        code: "file.text",
                        path: p,
                        message: "A text holds half of a surrogate pair (\\ud800–\\udfff on its own), which is no character."
                    ))
                }
                if key.unicodeScalars.count > PresetJSONScanner.maxKeyLength {
                    findings.append(PresetFormatFinding(
                        code: "file.longKey",
                        path: p,
                        message: "A field name is longer than \(PresetJSONScanner.maxKeyLength) characters."
                    ))
                    stopLexicalScan = true
                } else {
                    if keys.contains(key) {
                        let at = PresetJSONScanner.join(p, key)
                        findings.append(PresetFormatFinding(
                            code: "file.duplicateKey",
                            path: at,
                            message: "\(at) is there twice."
                        ))
                    }
                    keys.insert(key)
                }
            }
            stack[last] = .object(path: p, dict: dict, keys: keys, pendingKey: key)
        }

        private mutating func skipWhitespace() {
            while i < bytes.count {
                switch bytes[i] {
                case 0x20, 0x09, 0x0A, 0x0D: i += 1
                default: return
                }
            }
        }

        private mutating func expectLiteral(_ literal: [UInt8]) throws {
            guard i + literal.count <= bytes.count else { throw SyntaxError(message: "Unexpected end of JSON input.") }
            for (offset, expected) in literal.enumerated() {
                if bytes[i + offset] != expected { throw SyntaxError(message: "Unexpected token at byte \(i).") }
            }
            i += literal.count
        }

        private mutating func readString() throws -> (String, Bool) {
            guard i < bytes.count, bytes[i] == 0x22 else { throw SyntaxError(message: "Expected string at byte \(i).") }
            i += 1
            var out = [UInt8]()
            var hasLoneSurrogate = false
            while i < bytes.count {
                let b = bytes[i]
                if b == 0x22 { // '"'
                    i += 1
                    guard let s = String(bytes: out, encoding: .utf8) else {
                        throw SyntaxError(message: "Invalid UTF-8 string.")
                    }
                    return (s, hasLoneSurrogate)
                }
                if b < 0x20 {
                    throw SyntaxError(message: "Unescaped control character in string at byte \(i).")
                }
                if b == 0x5C { // '\'
                    i += 1
                    guard i < bytes.count else { throw SyntaxError(message: "Unterminated escape in string.") }
                    let esc = bytes[i]
                    i += 1
                    switch esc {
                    case 0x22: out.append(0x22)
                    case 0x5C: out.append(0x5C)
                    case 0x2F: out.append(0x2F)
                    case 0x62: out.append(0x08)
                    case 0x66: out.append(0x0C)
                    case 0x6E: out.append(0x0A)
                    case 0x72: out.append(0x0D)
                    case 0x74: out.append(0x09)
                    case 0x75: // \uXXXX
                        let code = try readHex4()
                        if (0xD800...0xDBFF).contains(code) {
                            // Check if followed by \uYYYY low surrogate
                            if i + 6 <= bytes.count, bytes[i] == 0x5C, bytes[i + 1] == 0x75 {
                                let saved = i
                                i += 2
                                let lo = try readHex4()
                                if (0xDC00...0xDFFF).contains(lo) {
                                    let scalarValue = 0x10000 + ((UInt32(code) - 0xD800) << 10) + (UInt32(lo) - 0xDC00)
                                    if let scalar = UnicodeScalar(scalarValue) {
                                        out.append(contentsOf: String(scalar).utf8)
                                    }
                                    continue
                                } else {
                                    i = saved
                                }
                            }
                            hasLoneSurrogate = true
                            out.append(contentsOf: "\u{FFFD}".utf8)
                        } else if (0xDC00...0xDFFF).contains(code) {
                            hasLoneSurrogate = true
                            out.append(contentsOf: "\u{FFFD}".utf8)
                        } else if let scalar = UnicodeScalar(code) {
                            out.append(contentsOf: String(scalar).utf8)
                        } else {
                            throw SyntaxError(message: "Invalid unicode escape.")
                        }
                    default:
                        throw SyntaxError(message: "Invalid escape sequence at byte \(i - 1).")
                    }
                } else {
                    out.append(b)
                    i += 1
                }
            }
            throw SyntaxError(message: "Unterminated string.")
        }

        private mutating func readHex4() throws -> UInt16 {
            guard i + 4 <= bytes.count else { throw SyntaxError(message: "Incomplete \\u escape.") }
            var val: UInt16 = 0
            for _ in 0..<4 {
                let b = bytes[i]
                i += 1
                let digit: UInt16
                switch b {
                case 0x30...0x39: digit = UInt16(b - 0x30)
                case 0x41...0x46: digit = UInt16(b - 0x41 + 10)
                case 0x61...0x66: digit = UInt16(b - 0x61 + 10)
                default: throw SyntaxError(message: "Invalid hex digit in \\u escape.")
                }
                val = (val << 4) | digit
            }
            return val
        }

        private mutating func readNumber() throws -> (Double, String) {
            let start = i
            if i < bytes.count, bytes[i] == 0x2D { i += 1 } // '-'
            guard i < bytes.count else { throw SyntaxError(message: "Invalid number.") }
            if bytes[i] == 0x30 {
                i += 1
                if i < bytes.count, (0x30...0x39).contains(bytes[i]) {
                    throw SyntaxError(message: "Leading zero in number.")
                }
            } else if (0x31...0x39).contains(bytes[i]) {
                i += 1
                while i < bytes.count, (0x30...0x39).contains(bytes[i]) { i += 1 }
            } else {
                throw SyntaxError(message: "Invalid number at byte \(i).")
            }
            if i < bytes.count, bytes[i] == 0x2E { // '.'
                i += 1
                guard i < bytes.count, (0x30...0x39).contains(bytes[i]) else {
                    throw SyntaxError(message: "Expected digit after decimal point.")
                }
                while i < bytes.count, (0x30...0x39).contains(bytes[i]) { i += 1 }
            }
            if i < bytes.count, bytes[i] == 0x65 || bytes[i] == 0x45 { // 'e' or 'E'
                i += 1
                if i < bytes.count, bytes[i] == 0x2B || bytes[i] == 0x2D { i += 1 }
                guard i < bytes.count, (0x30...0x39).contains(bytes[i]) else {
                    throw SyntaxError(message: "Expected digit in exponent.")
                }
                while i < bytes.count, (0x30...0x39).contains(bytes[i]) { i += 1 }
            }
            let token = String(decoding: bytes[start..<i], as: UTF8.self)
            // Swift's Double(token) returns .infinity on overflow (e.g. 1e400) and 0 on underflow (1e-400),
            // matching JavaScript Number().
            guard let num = Double(token) else {
                throw SyntaxError(message: "Invalid number \(token).")
            }
            return (num, token)
        }
    }
}
