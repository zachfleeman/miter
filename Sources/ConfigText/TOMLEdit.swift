import Foundation

/// Edits one setting in config text, keeping comments, order and unknown keys.
public enum TOMLEdit {
    /// A value to write.
    public enum Value: Equatable {
        case bool(Bool)
        case number(Double)
        case string(String)
        case strings([String])
        /// An inline table, `{ key = value, ... }`, in this key order.
        case table([Field])
        /// An array; `multiline` puts one item per line.
        case list([Value], multiline: Bool)

        public struct Field: Equatable {
            public let key: String
            public let value: Value
            public init(_ key: String, _ value: Value) { self.key = key; self.value = value }
        }

        /// The value as TOML text.
        public var toml: String {
            switch self {
            case .bool(let b): return b ? "true" : "false"
            case .number(let n):
                guard n.isFinite else { return "0" }
                if n == n.rounded(), abs(n) < 1e15 { return String(Int(n)) }
                var s = String(format: "%.3f", n)
                while s.hasSuffix("0") { s.removeLast() }
                if s.hasSuffix(".") { s.removeLast() }
                return s
            case .string(let s): return quote(s)
            case .strings(let a): return "[" + a.map(quote).joined(separator: ", ") + "]"
            case .table(let fields):
                return fields.isEmpty ? "{}" : "{ " + fields.map { TOMLEdit.key($0.key) + " = " + $0.value.toml }.joined(separator: ", ") + " }"
            case .list(let items, let multiline):
                if items.isEmpty { return "[]" }
                return multiline ? "[\n" + items.map { "  " + $0.toml + ",\n" }.joined() + "]"
                                 : "[" + items.map(\.toml).joined(separator: ", ") + "]"
            }
        }

        /// A parsed value to write back; table keys in `keyOrder`, then sorted.
        public init(_ v: TOMLValue, keyOrder: [String] = []) {
            switch v {
            case .string(let s): self = .string(s)
            case .number(let n): self = .number(n)
            case .bool(let b): self = .bool(b)
            case .array(let a): self = .list(a.map { Value($0, keyOrder: keyOrder) }, multiline: false)
            case .table(let t):
                let keys = keyOrder.filter { t[$0] != nil } + t.keys.filter { !keyOrder.contains($0) }.sorted()
                self = .table(keys.map { Field($0, Value(t[$0]!, keyOrder: keyOrder)) })
            }
        }

        private func quote(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\t", with: "\\t") + "\""
        }

        /// From command-line text (`ctl set`): true/false, a number, or a string.
        public init(parsing s: String) {
            if s == "true" { self = .bool(true) }
            else if s == "false" { self = .bool(false) }
            else if let n = Double(s), n.isFinite, abs(n) < 1e9 { self = .number(n) }
            else { self = .string(s) }
        }
    }

    /// `text` with `[section]` `key` set to `value`, in place; missing keys and
    /// sections are appended.
    public static func set(_ text: String, section: String, key: String, to value: Value) -> String {
        replace(text, section: section, key: key, with: key, value)
    }

    /// `text` with `[section]` `old` renamed to `new` and set to `value`, on the
    /// same line; added if `old` isn't there.
    public static func rename(_ text: String, section: String, key old: String, to new: String, value: Value) -> String {
        replace(text, section: section, key: old, with: new, value)
    }

    /// `text` with the entire body of `[section]` replaced by `body`, keeping all
    /// other sections and comments intact; appends `[section]` if absent.
    public static func replaceSection(_ text: String, section: String, body: String) -> String {
        guard isSectionName(section) else { return text }
        let crlf = text.contains("\r\n")
        let normalized = crlf ? text.replacingOccurrences(of: "\r\n", with: "\n") : text
        let eol = crlf ? "\r\n" : "\n"
        var lines = normalized.components(separatedBy: "\n")
        let bodyLines = body.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
            .components(separatedBy: "\n")
        guard let header = lines.firstIndex(where: { headerName($0) == section }) else {
            while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
            if !lines.isEmpty { lines.append("") }
            lines += ["[\(section)]"] + bodyLines + [""]
            return lines.joined(separator: eol)
        }
        let end = lines[(header + 1)...].firstIndex(where: { headerName($0) != nil }) ?? lines.count
        var replacement = bodyLines
        if end < lines.count { replacement.append("") } else { replacement.append("") }
        lines.replaceSubrange((header + 1)..<end, with: replacement)
        return lines.joined(separator: eol)
    }

    private static func replace(_ text: String, section: String, key: String, with newKey: String, _ value: Value) -> String {
        guard isSectionName(section) else { return text }
        let crlf = text.contains("\r\n")
        let normalized = crlf ? text.replacingOccurrences(of: "\r\n", with: "\n") : text
        let eol = crlf ? "\r\n" : "\n"
        var lines = normalized.components(separatedBy: "\n")
        let entry = Self.key(newKey) + " = " + value.toml
        guard let header = lines.firstIndex(where: { headerName($0) == section }) else {
            while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
            if !lines.isEmpty { lines.append("") }
            lines += ["[\(section)]", entry, ""]
            return lines.joined(separator: eol)
        }
        let end = lines[(header + 1)...].firstIndex(where: { headerName($0) != nil }) ?? lines.count
        var i = header + 1
        while i < end {
            if keyName(lines[i]) == key {
                // The old value may span several lines.
                let span = valueSpan(lines, from: i)
                let comment = trailingComment(lines[i + span - 1])
                let indent = String(lines[i].prefix { $0 == " " || $0 == "\t" })
                lines.replaceSubrange(i..<(i + span), with: [indent + entry + (comment.map { " " + $0 } ?? "")])
                return lines.joined(separator: eol)
            }
            i += valueSpan(lines, from: i)
        }
        // Missing key: after the section's last non-blank line.
        var at = end
        while at > header + 1, lines[at - 1].trimmingCharacters(in: .whitespaces).isEmpty { at -= 1 }
        lines.insert(entry, at: at)
        return lines.joined(separator: eol)
    }

    /// Dotted bare names only ("settings.border"): anything else could inject TOML.
    public static func isSectionName(_ s: String) -> Bool {
        !s.isEmpty && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }
    }

    /// A key as TOML writes it: bare if it can be, else quoted.
    public static func key(_ k: String) -> String {
        let bare = !k.isEmpty && k.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        return bare ? k : Value.string(k).toml
    }

    /// `text` without `[section]` `key`, all lines of its value included.
    public static func remove(_ text: String, section: String, key: String) -> String {
        let crlf = text.contains("\r\n")
        let normalized = crlf ? text.replacingOccurrences(of: "\r\n", with: "\n") : text
        let eol = crlf ? "\r\n" : "\n"
        var lines = normalized.components(separatedBy: "\n")
        guard let header = lines.firstIndex(where: { headerName($0) == section }) else { return text }
        let end = lines[(header + 1)...].firstIndex(where: { headerName($0) != nil }) ?? lines.count
        var i = header + 1
        while i < end {
            let span = valueSpan(lines, from: i)
            if keyName(lines[i]) == key {
                lines.removeSubrange(i..<(i + span))
                return lines.joined(separator: eol)
            }
            i += span
        }
        return text
    }

    /// "[a.b]" → "a.b"; nil for anything else (including "[[array.of.tables]]").
    static func headerName(_ line: String) -> String? {
        let t = stripComment(line).trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("["), !t.hasPrefix("[["), t.hasSuffix("]") else { return nil }
        return String(t.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
    }

    /// The key a `key = value` line sets (bare or quoted), else nil.
    static func keyName(_ line: String) -> String? { keyAndValue(line)?.key }

    /// A `key = value` line's key (unescaped) and the text after its `=`.
    static func keyAndValue(_ line: String) -> (key: String, value: Substring)? {
        let t = line.drop { $0 == " " || $0 == "\t" }
        guard let first = t.first, first != "#", first != "[" else { return nil }
        var key = ""
        var i = t.startIndex
        if first == "\"" || first == "'" {
            i = t.index(after: i)
            var closed = false
            while i < t.endIndex {
                let c = t[i]
                if first == "\"", c == "\\", t.index(after: i) < t.endIndex {
                    i = t.index(after: i)
                    switch t[i] { case "n": key.append("\n"); case "t": key.append("\t"); default: key.append(t[i]) }
                } else if c == first {
                    closed = true; i = t.index(after: i); break
                } else {
                    key.append(c)
                }
                i = t.index(after: i)
            }
            guard closed else { return nil }
            let rest = t[i...].drop { $0 == " " || $0 == "\t" }
            guard rest.first == "=" else { return nil }
            return (key, rest.dropFirst())
        }
        guard let eq = t.firstIndex(of: "=") else { return nil }
        key = t[..<eq].trimmingCharacters(in: .whitespaces)
        return key.isEmpty ? nil : (key, t[t.index(after: eq)...])
    }

    /// How many lines the entry starting at line `i` takes.
    static func valueSpan(_ lines: [String], from i: Int) -> Int {
        guard let kv = keyAndValue(lines[i]) else { return 1 }
        var depth = 0
        var j = i
        var s = String(kv.value)
        while true {
            depth += bracketDelta(stripComment(s))
            if depth <= 0 || j + 1 >= lines.count { return j - i + 1 }
            j += 1
            s = lines[j]
        }
    }

    /// Opening minus closing brackets/braces outside strings.
    static func bracketDelta(_ s: String) -> Int {
        var d = 0
        var quote: Character?
        var escaped = false
        for ch in s {
            if let q = quote {
                if escaped { escaped = false } else if ch == "\\" && q == "\"" { escaped = true } else if ch == q { quote = nil }
                continue
            }
            switch ch {
            case "\"", "'": quote = ch
            case "[", "{": d += 1
            case "]", "}": d -= 1
            default: break
            }
        }
        return d
    }

    /// The line without its `# comment` (a # inside a string isn't one).
    static func stripComment(_ line: String) -> String {
        guard let at = commentStart(line) else { return line }
        return String(line[..<at])
    }

    static func trailingComment(_ line: String) -> String? {
        guard let at = commentStart(line) else { return nil }
        return String(line[at...])
    }

    private static func commentStart(_ line: String) -> String.Index? {
        var quote: Character?
        var escaped = false
        var i = line.startIndex
        while i < line.endIndex {
            let ch = line[i]
            if let q = quote {
                if escaped { escaped = false } else if ch == "\\" && q == "\"" { escaped = true } else if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "#" {
                return i
            }
            i = line.index(after: i)
        }
        return nil
    }
}
