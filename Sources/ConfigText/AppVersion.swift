import Foundation

/// Semantic version parser and comparator for release update checks (`v0.3.3`, `0.3.3-rc1`).
public struct AppVersion: Comparable, Sendable, Equatable {
    public let parts: [Int]
    public let prerelease: String?

    public init?(_ raw: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        guard !s.isEmpty else { return nil }
        if let plus = s.firstIndex(of: "+") { s = String(s[..<plus]) }
        let core: String
        if let dash = s.firstIndex(of: "-") {
            core = String(s[..<dash])
            let pre = String(s[s.index(after: dash)...])
            guard !pre.isEmpty else { return nil }
            prerelease = pre
        } else {
            core = s
            prerelease = nil
        }
        let tokens = core.split(separator: ".", omittingEmptySubsequences: false)
        guard !tokens.isEmpty else { return nil }
        var nums: [Int] = []
        nums.reserveCapacity(tokens.count)
        for t in tokens {
            guard !t.isEmpty, t.allSatisfy(\.isASCII), t.allSatisfy(\.isNumber),
                  let n = Int(t), n >= 0 else { return nil }
            nums.append(n)
        }
        parts = nums
    }

    public static func == (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let n = max(lhs.parts.count, rhs.parts.count)
        for i in 0..<n {
            if (i < lhs.parts.count ? lhs.parts[i] : 0) != (i < rhs.parts.count ? rhs.parts[i] : 0) {
                return false
            }
        }
        return lhs.prerelease == rhs.prerelease
    }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let n = max(lhs.parts.count, rhs.parts.count)
        for i in 0..<n {
            let a = i < lhs.parts.count ? lhs.parts[i] : 0
            let b = i < rhs.parts.count ? rhs.parts[i] : 0
            if a != b { return a < b }
        }
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil): return false
        case (_?, nil): return true
        case (nil, _?): return false
        case (let a?, let b?): return a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    /// True only when both strings parse as versions and `candidate` is strictly newer than `current`.
    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let c = AppVersion(candidate), let cur = AppVersion(current) else { return false }
        return cur < c
    }

    /// Strips a leading `v`/`V` and surrounding whitespace for display.
    public static func normalized(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        return s
    }
}
