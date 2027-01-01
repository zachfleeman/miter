import Foundation

// TOML values and parser for the config file.

public indirect enum TOMLValue: Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([TOMLValue])
    case table([String: TOMLValue])

    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var number: Double? { if case .number(let n) = self { return n }; return nil }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var array: [TOMLValue]? { if case .array(let a) = self { return a }; return nil }
    public var table: [String: TOMLValue]? { if case .table(let t) = self { return t }; return nil }
}

/// Parser for the TOML subset Miter's config uses: sections, keys, strings, numbers,
/// booleans, arrays and inline tables.
public struct TOMLParser {
    private let c: [Character]
    private var i = 0
    public private(set) var entries: [(section: String, key: String, value: TOMLValue)] = []

    public init(_ text: String) { c = Array(text) }

    public struct ParseError: Error, CustomStringConvertible {
        public let message: String
        public var description: String { message }
    }

    public mutating func parse() throws -> [(section: String, key: String, value: TOMLValue)] {
        var section = ""
        while true {
            skipBlank(newlines: true)
            guard i < c.count else { break }
            if c[i] == "[" {
                i += 1
                var name = ""
                while i < c.count, c[i] != "]", c[i] != "\n", c[i] != "\r\n" { name.append(c[i]); i += 1 }
                guard i < c.count, c[i] == "]" else { throw err("unterminated section header") }
                i += 1
                section = name.trimmingCharacters(in: .whitespaces)
                continue
            }
            let key = try parseKey()
            skipBlank(newlines: false)
            guard i < c.count, c[i] == "=" else { throw err("expected '=' after \(key)") }
            i += 1
            skipBlank(newlines: false)
            entries.append((section, key, try parseValue()))
        }
        return entries
    }

    private func err(_ m: String) -> ParseError {
        let line = c[0..<min(i, c.count)].filter { $0 == "\n" || $0 == "\r\n" }.count + 1
        return ParseError(message: "config line \(line): \(m)")
    }

    private mutating func skipBlank(newlines: Bool) {
        while i < c.count {
            if c[i] == "#" { while i < c.count, c[i] != "\n", c[i] != "\r\n" { i += 1 } }
            else if c[i] == " " || c[i] == "\t" || c[i] == "\r" || (newlines && (c[i] == "\n" || c[i] == "\r\n")) { i += 1 }
            else { break }
        }
    }

    private mutating func parseKey() throws -> String {
        if c[i] == "\"" || c[i] == "'" { return try parseString() }
        var k = ""
        while i < c.count, c[i].isLetter || c[i].isNumber || "_-.".contains(c[i]) { k.append(c[i]); i += 1 }
        if k.isEmpty { throw err("bad key") }
        return k
    }

    private mutating func parseString() throws -> String {
        let quote = c[i]
        i += 1
        var s = ""
        while i < c.count, c[i] != quote {
            if quote == "\"", c[i] == "\\", i + 1 < c.count {
                i += 1
                switch c[i] { case "n": s.append("\n"); case "t": s.append("\t"); default: s.append(c[i]) }
            } else { s.append(c[i]) }
            i += 1
        }
        guard i < c.count else { throw err("unterminated string") }
        i += 1
        return s
    }

    private mutating func parseValue() throws -> TOMLValue {
        guard i < c.count else { throw err("missing value") }
        switch c[i] {
        case "\"", "'":
            return .string(try parseString())
        case "[":
            i += 1
            var items: [TOMLValue] = []
            while true {
                skipBlank(newlines: true)
                guard i < c.count else { throw err("unterminated array") }
                if c[i] == "]" { i += 1; break }
                items.append(try parseValue())
                skipBlank(newlines: true)
                if i < c.count, c[i] == "," { i += 1 }
            }
            return .array(items)
        case "{":
            i += 1
            var t: [String: TOMLValue] = [:]
            while true {
                skipBlank(newlines: false)
                guard i < c.count else { throw err("unterminated table") }
                if c[i] == "}" { i += 1; break }
                let k = try parseKey()
                skipBlank(newlines: false)
                guard i < c.count, c[i] == "=" else { throw err("expected '=' in table") }
                i += 1
                skipBlank(newlines: false)
                t[k] = try parseValue()
                skipBlank(newlines: false)
                if i < c.count, c[i] == "," { i += 1 }
            }
            return .table(t)
        default:
            var w = ""
            let stops: Set<Character> = [" ", "\t", "\r", "\n", "\r\n", ",", "}", "]", "#"]
            while i < c.count, !stops.contains(c[i]) { w.append(c[i]); i += 1 }
            if w == "true" { return .bool(true) }
            if w == "false" { return .bool(false) }
            if let n = Double(w), n.isFinite, abs(n) < 1e9 { return .number(n) }
            throw err("bad value '\(w)'")
        }
    }
}

