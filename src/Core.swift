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
