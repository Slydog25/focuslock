// Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
// Pure logic for site rules, focus profiles, schedules, history and emergency passes. Foundation
// only, so tests/ can compile it with Core.swift. Reading and writing the files lives in Features.swift.
import Foundation

// MARK: - Site rules

extension FocusLockCore {
    /// A website rule: "example.com" (the domain and its subdomains) or "example.com/path" (that
    /// path and everything under it). Lowercased; scheme, "www.", port, query, fragment and
    /// trailing slashes dropped. nil if it isn't a website. Must match normalise_site in src/focuslock.
    static func normaliseSite(_ input: String) -> String? {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let r = s.range(of: "://") { s = String(s[r.upperBound...]) }
        // Query and fragment go first, so a "/" inside them isn't taken for the path
        if let i = s.firstIndex(where: { $0 == "?" || $0 == "#" }) { s = String(s[..<i]) }
        var host = s, path = ""
        if let i = s.firstIndex(of: "/") {
            host = String(s[..<i])
            path = String(s[i...])
        }
        if let i = host.firstIndex(of: ":") { host = String(host[..<i]) }
        if host.hasPrefix("www.") { host = String(host.dropFirst(4)) }
        while host.hasSuffix(".") { host.removeLast() }
        guard host.range(of: "^[a-z0-9-]+(\\.[a-z0-9-]+)+$", options: .regularExpression) != nil else { return nil }
        while path.hasSuffix("/") { path.removeLast() }
        // Collapse "//" runs so "a.com//x" and "a.com/x" are the same rule
        while path.contains("//") { path = path.replacingOccurrences(of: "//", with: "/") }
        if path.isEmpty { return host }
        guard path.range(of: "^(/[a-z0-9._~%+=&@:!,;-]+)+$", options: .regularExpression) != nil else { return nil }
        return host + path
    }

    /// The host and path of a normalised rule.
    static func splitSite(_ rule: String) -> (host: String, path: String) {
        if let i = rule.firstIndex(of: "/") { return (String(rule[..<i]), String(rule[i...])) }
        return (rule, "")
    }

    /// True when the URL falls under the rule: same host or a subdomain, and (for a path rule)
    /// the same path or one below it.
    static func siteRule(_ rule: String, matches urlString: String) -> Bool {
        guard let url = URL(string: urlString), let rawHost = url.host?.lowercased() else { return false }
        var host = rawHost
        while host.hasSuffix(".") { host.removeLast() }
        let (rHost, rPath) = splitSite(rule)
        guard host == rHost || host.hasSuffix("." + rHost) else { return false }
        guard !rPath.isEmpty else { return true }
        var path = url.path.lowercased()
        while path.contains("//") { path = path.replacingOccurrences(of: "//", with: "/") }
        return path == rPath || path.hasPrefix(rPath + "/")
    }

    /// Host names to block system-wide for a domain rule. /etc/hosts has no wildcards, so the
    /// common subdomains are listed too. Path rules can't be blocked this way and give [].
    static func hostsEntries(forRule rule: String) -> [String] {
        let (host, path) = splitSite(rule)
        guard path.isEmpty else { return [] }
        var out = [host]
        for sub in ["www", "m", "mobile", "web", "app"] where !host.hasPrefix(sub + ".") {
            out.append(sub + "." + host)
        }
        return out
    }
}

// MARK: - Block categories

struct BlockCategory {
    let id: String
    let name: String
    let sites: [String]
    let apps: [String]   // bundle ids

    static let all: [BlockCategory] = [
        BlockCategory(id: "social", name: "Social media",
                      sites: ["facebook.com", "instagram.com", "x.com", "twitter.com", "tiktok.com",
                              "reddit.com", "snapchat.com", "threads.net", "bsky.app", "pinterest.com",
                              "tumblr.com", "discord.com", "messenger.com"],
                      apps: ["com.hnc.Discord", "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram",
                             "com.facebook.archon.developerID"]),
        BlockCategory(id: "video", name: "Video and streaming",
                      sites: ["youtube.com", "youtu.be", "netflix.com", "twitch.tv", "hulu.com",
                              "disneyplus.com", "max.com", "primevideo.com", "vimeo.com", "crunchyroll.com",
                              "tv.apple.com"],
                      apps: ["com.apple.TV", "com.netflix.Netflix"]),
        BlockCategory(id: "news", name: "News",
                      sites: ["news.google.com", "cnn.com", "foxnews.com", "nytimes.com", "bbc.com",
                              "bbc.co.uk", "theguardian.com", "washingtonpost.com", "news.ycombinator.com",
                              "apnews.com", "reuters.com", "nbcnews.com", "wsj.com"],
                      apps: ["com.apple.news", "com.apple.stocks"]),
        BlockCategory(id: "shopping", name: "Shopping",
                      sites: ["amazon.com", "ebay.com", "etsy.com", "walmart.com", "target.com",
                              "aliexpress.com", "temu.com", "shein.com", "bestbuy.com"],
                      apps: []),
        BlockCategory(id: "games", name: "Games",
                      sites: ["store.steampowered.com", "steamcommunity.com", "roblox.com", "chess.com",
                              "lichess.org", "epicgames.com", "itch.io", "poki.com", "coolmathgames.com",
                              "miniclip.com"],
                      apps: ["com.valvesoftware.steam", "com.roblox.RobloxPlayer", "com.epicgames.EpicGamesLauncher",
                             "com.apple.games", "com.mojang.minecraftlauncher"]),
    ]

    static func find(_ id: String) -> BlockCategory? {
        let key = id.lowercased()
        return all.first { $0.id == key || $0.name.lowercased() == key }
    }
}

// MARK: - Profiles

/// A saved setup for a lock: what the lock covers, independent of how long it runs.
struct FocusProfile: Codable, Equatable {
    enum Mode: String, Codable, CaseIterable {
        case screen   // the whole screen
        case allow    // only these apps and websites
        case block    // everything except these apps and websites
    }
    var id: String
    var name: String
    var mode: Mode
    var apps: [String] = []        // bundle ids
    var sites: [String] = []       // normalised site rules
    var keywords: [String] = []    // block mode: URLs containing these are blocked
    var categories: [String] = []  // block mode: BlockCategory ids
    var network: Bool = false      // block mode: block the sites in every browser (needs the helper)

    /// Sites with the chosen categories' sites added, without duplicates.
    var allSites: [String] {
        var out = sites
        for c in categories.compactMap(BlockCategory.find) {
            for s in c.sites where !out.contains(s) { out.append(s) }
        }
        return out
    }

    /// Arguments for `focuslock start/until/pomodoro` that apply this profile.
    var cliArguments: [String] {
        switch mode {
        case .screen: return []
        case .allow:
            return apps.flatMap { ["--app", $0] } + sites.flatMap { ["--site", $0] }
        case .block:
            var out = ["--block"]
            out += apps.flatMap { ["--app", $0] }
            out += sites.flatMap { ["--site", $0] }
            out += categories.flatMap { ["--category", $0] }
            out += keywords.flatMap { ["--keyword", $0] }
            if network { out.append("--network") }
            return out
        }
    }

    /// Why this profile can't start a lock, or nil if it can.
    var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Give the profile a name" }
        switch mode {
        case .screen: return nil
        case .allow:
            return apps.isEmpty ? "Choose at least one app to stay in" : nil
        case .block:
            if apps.isEmpty && allSites.isEmpty && keywords.isEmpty {
                return "Choose at least one app, website or category to block"
            }
            return nil
        }
    }
}

// MARK: - Schedules

/// A weekly window when a lock starts by itself, using a profile.
struct FocusSchedule: Codable, Equatable {
    var id: String
    var name: String
    var days: [Int]          // Calendar weekdays: 1 = Sunday ... 7 = Saturday
    var start: Int           // minutes after midnight
    var end: Int             // minutes after midnight; at or before start means it ends the next day
    var profile: String?     // profile id; nil = whole screen
    var enabled: Bool = true

    static let maxLength = 12 * 60

    /// Minutes the window lasts.
    var length: Int {
        let l = (end - start + 1440) % 1440
        return l == 0 ? 1440 : l
    }

    var problem: String? {
        if days.isEmpty { return "Choose at least one day" }
        if !(0..<1440).contains(start) || !(0..<1440).contains(end) { return "Invalid time" }
        if start == end { return "Start and end can't be the same time" }
        if length < 5 { return "A scheduled lock must be at least 5 minutes" }
        if length > Self.maxLength { return "A scheduled lock can be at most 12 hours" }
        return nil
    }

    private func at(_ day: Date, minutes: Int, _ cal: Calendar) -> Date? {
        cal.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: day)
    }

    /// The window that starts on `day`'s date, if the schedule runs that weekday.
    func window(onDayOf day: Date, calendar cal: Calendar) -> (start: Date, end: Date)? {
        let midnight = cal.startOfDay(for: day)
        guard days.contains(cal.component(.weekday, from: midnight)),
              let s = at(midnight, minutes: start, cal) else { return nil }
        let endDay = end > start ? midnight : (cal.date(byAdding: .day, value: 1, to: midnight) ?? midnight)
        guard let e = at(endDay, minutes: end, cal), e > s else { return nil }
        return (s, e)
    }

    /// The window that contains `now`, if any.
    func window(containing now: Date, calendar cal: Calendar) -> (start: Date, end: Date)? {
        guard enabled, problem == nil else { return nil }
        for offset in [0, -1] {
            guard let day = cal.date(byAdding: .day, value: offset, to: now),
                  let w = window(onDayOf: day, calendar: cal) else { continue }
            if w.start <= now && now < w.end { return w }
        }
        return nil
    }

    /// The next window that starts after `now`, within a week.
    func nextWindow(after now: Date, calendar cal: Calendar) -> (start: Date, end: Date)? {
        guard enabled, problem == nil else { return nil }
        for offset in 0...7 {
            guard let day = cal.date(byAdding: .day, value: offset, to: now),
                  let w = window(onDayOf: day, calendar: cal) else { continue }
            if w.start > now { return w }
        }
        return nil
    }

    /// "Mon–Fri", "Weekends", "Every day", "Mon, Wed, Fri".
    static func describeDays(_ days: [Int]) -> String {
        let set = Set(days)
        if set.count == 7 { return "Every day" }
        if set == [2, 3, 4, 5, 6] { return "Weekdays" }
        if set == [1, 7] { return "Weekends" }
        let names = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        // Monday first
        let order = [2, 3, 4, 5, 6, 7, 1].filter { set.contains($0) }
        return order.map { names[$0 - 1] }.joined(separator: ", ")
    }

    /// "9:00 AM" style for minutes after midnight.
    static func describeTime(_ minutes: Int) -> String {
        let h = minutes / 60, m = minutes % 60
        let h12 = h % 12 == 0 ? 12 : h % 12
        return String(format: "%d:%02d %@", h12, m, h < 12 ? "AM" : "PM")
    }

    /// Parses "9", "9am", "9:30pm", "21:30" into minutes after midnight (no am/pm: 24-hour).
    static func parseTime(_ text: String) -> Int? {
        let t = text.lowercased().replacingOccurrences(of: " ", with: "")
        guard let m = t.range(of: "^([0-9]{1,2})(:([0-9]{2}))?(am|pm)?$", options: .regularExpression) else { return nil }
        let s = String(t[m])
        var ampm = ""
        var body = s
        if s.hasSuffix("am") || s.hasSuffix("pm") { ampm = String(s.suffix(2)); body = String(s.dropLast(2)) }
        let parts = body.split(separator: ":")
        guard let h = Int(parts[0]) else { return nil }
        let mins = parts.count > 1 ? Int(parts[1]) ?? 99 : 0
        guard mins < 60 else { return nil }
        if ampm.isEmpty {
            guard h < 24 else { return nil }
            return h * 60 + mins
        }
        guard (1...12).contains(h) else { return nil }
        var hh = h % 12
        if ampm == "pm" { hh += 12 }
        return hh * 60 + mins
    }

    /// Parses "mon-fri", "weekdays", "weekends", "daily", "mon,wed,fri", "sat-sun".
    static func parseDays(_ text: String) -> [Int]? {
        let names = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
        let t = text.lowercased().replacingOccurrences(of: " ", with: "")
        switch t {
        case "daily", "everyday", "all": return [1, 2, 3, 4, 5, 6, 7]
        case "weekdays": return [2, 3, 4, 5, 6]
        case "weekends", "weekend": return [1, 7]
        default: break
        }
        func day(_ s: Substring) -> Int? {
            guard s.count >= 3, let i = names.firstIndex(of: String(s.prefix(3))) else { return nil }
            return i + 1
        }
        var out: [Int] = []
        for part in t.split(separator: ",") {
            let ends = part.split(separator: "-")
            if ends.count == 2, let a = day(ends[0]), let b = day(ends[1]) {
                // Walk forward through the week, so fri-mon works
                var d = a
                while true {
                    if !out.contains(d) { out.append(d) }
                    if d == b { break }
                    d = d % 7 + 1
                }
            } else if ends.count == 1, let a = day(ends[0]) {
                if !out.contains(a) { out.append(a) }
            } else {
                return nil
            }
        }
        return out.isEmpty ? nil : out.sorted()
    }
}

// MARK: - History

/// One finished lock, as written to history.jsonl.
struct HistoryEntry: Codable, Equatable {
    enum Outcome: String, Codable {
        case completed   // ran to the end
        case code        // ended with the emergency code
        case text        // ended by a text message
        case pass        // ended with an emergency pass
    }
    var start: Double          // epoch seconds
    var plannedEnd: Double
    var end: Double
    var outcome: Outcome
    var kind: String           // timer, until, pomodoro, schedule
    var mode: String           // screen, allow, block
    var label: String?         // profile or schedule name
    var focusSeconds: Double   // time locked in focus (Pomodoro breaks not counted)
    var attempts: Int = 0      // times a blocked app or site was sent away
    var rating: Int?           // reflection: 1 distracted, 2 mixed, 3 focused
    var note: String?
}

struct HistorySummary: Equatable {
    var todaySeconds: Double
    var weekSeconds: Double        // last 7 days, today included
    var streakDays: Int            // consecutive days with focus time, ending today or yesterday
    var sessions: Int              // all time
    var completed: Int             // all time, ran to the end
    var perDay: [Double]           // last 7 days, oldest first, today last
}

extension FocusLockCore {
    /// Focus seconds of a session between `start` and `end`, leaving out Pomodoro breaks.
    static func focusSeconds(start: Double, end: Double, pomodoro: Pomodoro?) -> Double {
        guard end > start else { return 0 }
        guard let p = pomodoro, p.brk > 0 else { return end - start }
        let ps = p.start.timeIntervalSince1970
        let cycle = p.focus + p.brk
        var total = 0.0
        for r in 0..<p.rounds {
            let fs = ps + Double(r) * cycle, fe = fs + p.focus
            total += max(0, min(fe, end) - max(fs, start))
        }
        return total
    }

    static func summarize(_ entries: [HistoryEntry], now: Date, calendar cal: Calendar) -> HistorySummary {
        let today = cal.startOfDay(for: now)
        var perDay = [Double](repeating: 0, count: 7)
        var byDay: [Date: Double] = [:]
        for e in entries {
            // Credit the session to the day it started
            let day = cal.startOfDay(for: Date(timeIntervalSince1970: e.start))
            byDay[day, default: 0] += e.focusSeconds
            let diff = cal.dateComponents([.day], from: day, to: today).day ?? 99
            if (0..<7).contains(diff) { perDay[6 - diff] += e.focusSeconds }
        }
        var streak = 0
        var day = today
        if (byDay[day] ?? 0) <= 0, let y = cal.date(byAdding: .day, value: -1, to: day) { day = y }
        while (byDay[day] ?? 0) > 0 {
            streak += 1
            guard let prev = cal.date(byAdding: .day, value: -1, to: day) else { break }
            day = prev
        }
        return HistorySummary(todaySeconds: perDay[6], weekSeconds: perDay.reduce(0, +), streakDays: streak,
                              sessions: entries.count,
                              completed: entries.filter { $0.outcome == .completed }.count,
                              perDay: perDay)
    }

    /// "2 hr 5 min", "45 min", "0 min".
    static func describeSpan(_ seconds: Double) -> String {
        let m = Int(seconds / 60)
        if m < 60 { return "\(m) min" }
        return m % 60 == 0 ? "\(m / 60) hr" : "\(m / 60) hr \(m % 60) min"
    }
}

// MARK: - Emergency passes

/// Passes end a lock without the code, a few times a week. Lowering the allowance takes effect at
/// once; raising it only after a week, so it can't be raised on the spot to get out of a lock.
/// File "passes": "perweek N", optional "pending N FROM_EPOCH", and one "used EPOCH" per pass.
struct PassPolicy: Equatable {
    static let maxPerWeek = 3
    static let raiseDelay: TimeInterval = 7 * 86400
    static let window: TimeInterval = 7 * 86400

    var perWeek: Int = 0
    var pending: (count: Int, from: Double)? = nil
    var used: [Double] = []

    static func == (a: PassPolicy, b: PassPolicy) -> Bool {
        a.perWeek == b.perWeek && a.used == b.used && a.pending?.count == b.pending?.count && a.pending?.from == b.pending?.from
    }

    static func parse(_ text: String) -> PassPolicy {
        var p = PassPolicy()
        for line in text.split(whereSeparator: \.isNewline) {
            let f = line.split(separator: " ")
            guard let key = f.first else { continue }
            switch key {
            case "perweek": if f.count == 2, let n = Int(f[1]) { p.perWeek = min(max(n, 0), maxPerWeek) }
            case "pending":
                if f.count == 3, let n = Int(f[1]), let t = Double(f[2]) { p.pending = (min(max(n, 0), maxPerWeek), t) }
            case "used": if f.count == 2, let t = Double(f[1]) { p.used.append(t) }
            default: continue
            }
        }
        p.used.sort()
        return p
    }

    func serialized() -> String {
        var out = "perweek \(perWeek)\n"
        if let p = pending { out += "pending \(p.count) \(Int(p.from))\n" }
        for u in used { out += "used \(Int(u))\n" }
        return out
    }

    /// The allowance in force at `now`, with any pending raise that's due.
    func effective(at now: Date) -> PassPolicy {
        var p = self
        if let pend = p.pending, now.timeIntervalSince1970 >= pend.from {
            p.perWeek = pend.count
            p.pending = nil
        }
        // Old uses don't matter any more
        let cutoff = now.timeIntervalSince1970 - Self.window
        p.used = p.used.filter { $0 > cutoff }
        return p
    }

    func remaining(at now: Date) -> Int {
        let p = effective(at: now)
        return max(0, p.perWeek - p.used.count)
    }

    /// When the next pass comes back, if all are used.
    func nextReturn(at now: Date) -> Date? {
        let p = effective(at: now)
        guard p.perWeek > 0, p.used.count >= p.perWeek, let oldest = p.used.first else { return nil }
        return Date(timeIntervalSince1970: oldest + Self.window)
    }

    /// The policy after asking for `count` passes a week.
    func setting(_ count: Int, at now: Date) -> PassPolicy {
        var p = effective(at: now)
        let n = min(max(count, 0), Self.maxPerWeek)
        if n <= p.perWeek {
            p.perWeek = n
            p.pending = nil
        } else {
            p.pending = (n, now.timeIntervalSince1970 + Self.raiseDelay)
        }
        return p
    }

    func using(at now: Date) -> PassPolicy? {
        guard remaining(at: now) > 0 else { return nil }
        var p = effective(at: now)
        p.used.append(now.timeIntervalSince1970.rounded())
        return p
    }
}
