import Foundation

/// Change one setting in a config file's text and leave everything else as
/// it was: comments, blank lines, key order, and keys Miter doesn't use (the
/// file is a rift config too). Used by the settings window and `ctl set`.
public enum TOMLEdit {
    /// A value to write.
    public enum Value: Equatable {
        case bool(Bool)
        case number(Double)
        case string(String)
        case strings([String])
        /// An inline table, `{ key = value, ... }`, in this key order.
        case table([Field])
        /// An array; `multiline` puts one item per line (as app_rules are written).
        case list([Value], multiline: Bool)

        public struct Field: Equatable {
            public let key: String
            public let value: Value
            public init(_ key: String, _ value: Value) { self.key = key; self.value = value }
        }

        /// TOML for it: whole numbers without a decimal point (as the user's
        /// file writes them), strings quoted and escaped.
        public var toml: String {
            switch self {
            case .bool(let b): return b ? "true" : "false"
            case .number(let n):
                if n == n.rounded(), abs(n) < 1e15 { return String(Int(n)) }
                var s = String(format: "%.3f", n)
                while s.hasSuffix("0") { s.removeLast() }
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

        /// A parsed value, to write back (an inline table's keys in `keyOrder`
        /// first, then the rest alphabetically, so rewrites are stable).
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
            else if let n = Double(s) { self = .number(n) }
            else { self = .string(s) }
        }
    }

    /// `text` with `key` in `[section]` set to `value`. The key's line is
    /// rewritten in place (keeping a trailing comment); a missing key goes at
    /// the end of its section, and a missing section at the end of the file.
    public static func set(_ text: String, section: String, key: String, to value: Value) -> String {
        var lines = text.components(separatedBy: "\n")
        let entry = Self.key(key) + " = " + value.toml
        guard let header = lines.firstIndex(where: { headerName($0) == section }) else {
            // No such section: add it at the end.
            while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
            if !lines.isEmpty { lines.append("") }
            lines += ["[\(section)]", entry, ""]
            return lines.joined(separator: "\n")
        }
        let end = lines[(header + 1)...].firstIndex(where: { headerName($0) != nil }) ?? lines.count
        var i = header + 1
        while i < end {
            if keyName(lines[i]) == key {
                // The old value may run over several lines (an array).
                let span = valueSpan(lines, from: i)
                let comment = trailingComment(lines[i + span - 1])
                let indent = String(lines[i].prefix { $0 == " " || $0 == "\t" })
                lines.replaceSubrange(i..<(i + span), with: [indent + entry + (comment.map { " " + $0 } ?? "")])
                return lines.joined(separator: "\n")
            }
            i += valueSpan(lines, from: i)
        }
        // Missing key: after the section's last non-blank line.
        var at = end
        while at > header + 1, lines[at - 1].trimmingCharacters(in: .whitespaces).isEmpty { at -= 1 }
        lines.insert(entry, at: at)
        return lines.joined(separator: "\n")
    }

    /// A key as TOML writes it: bare if it can be, else quoted.
    public static func key(_ k: String) -> String {
        let bare = !k.isEmpty && k.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        return bare ? k : Value.string(k).toml
    }

    /// `text` without `key` in `[section]` (all the lines its value takes, and
    /// a trailing comment with it). Unchanged if it isn't there.
    public static func remove(_ text: String, section: String, key: String) -> String {
        var lines = text.components(separatedBy: "\n")
        guard let header = lines.firstIndex(where: { headerName($0) == section }) else { return text }
        let end = lines[(header + 1)...].firstIndex(where: { headerName($0) != nil }) ?? lines.count
        var i = header + 1
        while i < end {
            let span = valueSpan(lines, from: i)
            if keyName(lines[i]) == key {
                lines.removeSubrange(i..<(i + span))
                return lines.joined(separator: "\n")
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
    static func keyName(_ line: String) -> String? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard let first = t.first, first != "#", first != "[" else { return nil }
        if first == "\"" || first == "'" {
            let rest = t.dropFirst()
            guard let close = rest.firstIndex(of: first) else { return nil }
            let after = rest[rest.index(after: close)...].trimmingCharacters(in: .whitespaces)
            return after.hasPrefix("=") ? String(rest[..<close]) : nil
        }
        guard let eq = t.firstIndex(of: "=") else { return nil }
        let k = t[..<eq].trimmingCharacters(in: .whitespaces)
        return k.isEmpty ? nil : k
    }

    /// How many lines the entry starting at `i` takes (1, or more for a
    /// multi-line array or inline table). Non-entry lines count as 1.
    static func valueSpan(_ lines: [String], from i: Int) -> Int {
        guard keyName(lines[i]) != nil, let eq = lines[i].firstIndex(of: "=") else { return 1 }
        var depth = 0
        var j = i
        var s = String(lines[i][lines[i].index(after: eq)...])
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
