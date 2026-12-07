// Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
// Pure logic shared by the app and the tests. Foundation only, so tests/ can compile it on its own.
// The zsh CLI (src/focuslock) has its own copy of each function; tests/run.sh checks they agree.
import Foundation

enum FocusLockCore {
    /// Straighten curly quotes, lowercase, split on whitespace, join with single spaces.
    /// Must match normalise_phrase in src/focuslock.
    static func normalisePhrase(_ text: String) -> String {
        var s = text
        s = s.replacingOccurrences(of: "\u{2019}", with: "'")
        s = s.replacingOccurrences(of: "\u{2018}", with: "'")
        s = s.replacingOccurrences(of: "\u{201C}", with: "\"")
        s = s.replacingOccurrences(of: "\u{201D}", with: "\"")
        s = s.lowercased()
        return s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// "https://www.Docs.Google.com/document/x" -> "docs.google.com", or nil if it isn't a domain.
    /// Must match normalise_domain in src/focuslock.
    static func normaliseDomain(_ input: String) -> String? {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let r = s.range(of: "://") { s = String(s[r.upperBound...]) }
        if let i = s.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) { s = String(s[..<i]) }
        if let i = s.firstIndex(of: ":") { s = String(s[..<i]) }
        if s.hasPrefix("www.") { s = String(s.dropFirst(4)) }
        while s.hasSuffix(".") { s.removeLast() }
        guard s.range(of: "^[a-z0-9-]+(\\.[a-z0-9-]+)+$", options: .regularExpression) != nil else { return nil }
        return s
    }
}

func normalisePhrase(_ text: String) -> String { FocusLockCore.normalisePhrase(text) }

extension FocusLockCore {
    /// True when `candidate` ("v1.2.0", "1.2") is a later version than `current` ("1.1").
    /// Compares dot-separated numbers; missing parts count as 0 and anything after the digits of a
    /// part (such as "-beta") is ignored.
    static func isNewerVersion(_ candidate: String, than current: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            var s = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
            return s.split(separator: ".", omittingEmptySubsequences: false)
                .map { Int($0.prefix(while: { $0.isASCII && $0.isNumber })) ?? 0 }
        }
        let a = parts(candidate), b = parts(current)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// The text of a Messages `attributedBody` blob: an NSAttributedString in Apple's old
    /// "typedstream" archive format. Reads the first NSString's bytes directly, so it doesn't need
    /// the deprecated NSUnarchiver. Returns nil for anything that doesn't look like one.
    static func attributedBodyText(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        let header: [UInt8] = [0x04, 0x0B] + Array("streamtyped".utf8)
        guard bytes.count > header.count, Array(bytes.prefix(header.count)) == header else { return nil }
        func find(_ needle: [UInt8], from start: Int) -> Int? {
            guard needle.count <= bytes.count else { return nil }
            var i = start
            while i + needle.count <= bytes.count {
                if bytes[i] == needle[0] && Array(bytes[i..<(i + needle.count)]) == needle { return i }
                i += 1
            }
            return nil
        }
        // The string's class name, then a short run of type bytes ending in "+" (0x2B), then the length
        let markers = ["NSString", "NSMutableString"].map { Array($0.utf8) }
        guard let classEnd = markers.compactMap({ m in find(m, from: header.count).map { $0 + m.count } }).min()
        else { return nil }
        var i = classEnd
        let limit = min(bytes.count, classEnd + 16)
        while i < limit && bytes[i] != 0x2B { i += 1 }
        guard i < limit else { return nil }
        i += 1
        func readLE(_ n: Int) -> Int? {
            guard i + n <= bytes.count else { return nil }
            var v = 0
            for k in 0..<n { v |= Int(bytes[i + k]) << (8 * k) }
            i += n
            return v
        }
        guard i < bytes.count else { return nil }
        let first = bytes[i]; i += 1
        let length: Int
        switch first {
        case 0x81: guard let v = readLE(2) else { return nil }; length = v
        case 0x82: guard let v = readLE(4) else { return nil }; length = v
        default:
            guard first < 0x80 else { return nil }
            length = Int(first)
        }
        guard length >= 0, i + length <= bytes.count else { return nil }
        return String(bytes: bytes[i..<(i + length)], encoding: .utf8)
    }
}


/// A Pomodoro session: ROUNDS focus phases with a break between each pair (no break after the last).
struct Pomodoro {
    let focus: TimeInterval
    let brk: TimeInterval
    let rounds: Int
    let start: Date

    /// Parses the pomodoro file's one line: "FOCUS_SECS BREAK_SECS ROUNDS START_EPOCH".
    static func parse(_ str: String) -> Pomodoro? {
        let parts = str.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
        guard parts.count == 4,
              let focus = TimeInterval(parts[0]), focus > 0,
              let brk = TimeInterval(parts[1]), brk >= 0,
              let rounds = Int(parts[2]), rounds > 0,
              let startEpoch = TimeInterval(parts[3]) else { return nil }
        return Pomodoro(focus: focus, brk: brk, rounds: rounds,
                        start: Date(timeIntervalSince1970: startEpoch))
    }

    /// Phase at a moment. round is 1-based. Before the start (clock moved back) counts as the
    /// first focus phase. Must match pomodoro_phase in src/focuslock.
    func phase(at now: Date) -> (isBreak: Bool, round: Int, phaseEnd: Date) {
        let cycle = focus + brk
        let e = max(0, now.timeIntervalSince(start))
        let r = Int(floor(e / cycle))
        let within = e - Double(r) * cycle
        if within < focus {
            let end = start.addingTimeInterval(Double(r) * cycle + focus)
            return (false, r + 1, end)
        } else {
            let end = start.addingTimeInterval(Double(r + 1) * cycle)
            return (true, r + 1, end)
        }
    }
}
