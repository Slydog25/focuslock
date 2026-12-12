// Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
// Test runner for src/Core.swift. Built by tests/run.sh with: swiftc src/Core.swift tests/swift/main.swift
//   core-tests check FIXTURE_DIR   Run the fixture tests and the Swift-only tests
//   core-tests domain|phrase       Read escaped inputs on stdin, print one result per line
//   core-tests phase               Read "FOCUS BREAK START NOW" lines, print "PHASE ROUND END"
// Escapes in inputs: \t \n \r \\ \uXXXX, the same as tests/cli.zsh.
import Foundation

func unescape(_ s: String) -> String {
    var out = ""
    var chars = Array(s)[...]
    while let c = chars.popFirst() {
        guard c == "\\", let next = chars.popFirst() else { out.append(c); continue }
        switch next {
        case "t": out.append("\t")
        case "n": out.append("\n")
        case "r": out.append("\r")
        case "\\": out.append("\\")
        case "u":
            let hex = String(chars.prefix(4))
            if hex.count == 4, let v = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(v) {
                out.unicodeScalars.append(scalar)
                chars = chars.dropFirst(4)
            } else {
                out.append("\\u")
            }
        default: out.append("\\"); out.append(next)
        }
    }
    return out
}

func domainResult(_ input: String) -> String { FocusLockCore.normaliseDomain(input) ?? "-" }
func siteResult(_ input: String) -> String { FocusLockCore.normaliseSite(input) ?? "-" }

func phaseResult(_ fields: [String]) -> String? {
    let n = fields.compactMap { Double($0) }
    guard n.count == 4 else { return nil }
    let p = Pomodoro(focus: n[0], brk: n[1], rounds: 1, start: Date(timeIntervalSince1970: n[2]))
    let r = p.phase(at: Date(timeIntervalSince1970: n[3]))
    return "\(r.isBreak ? "break" : "focus") \(r.round) \(Int(r.phaseEnd.timeIntervalSince1970.rounded()))"
}

/// Lines of a file without blank lines and # comments. Splits on "\n" only, so a lone "\r"
/// stays part of its line just as zsh's read keeps it.
func fixtureLines(_ path: String) -> [String] {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
        FileHandle.standardError.write(Data("Can't read \(path)\n".utf8))
        exit(2)
    }
    return text.components(separatedBy: "\n").filter { !$0.isEmpty && !$0.hasPrefix("#") }
}

var total = 0
var failures = 0
func expect(_ name: String, _ input: String, _ got: String, _ want: String) {
    total += 1
    if got != want {
        failures += 1
        print("FAIL \(name): input \(input.debugDescription)\n  got:  \(got.debugDescription)\n  want: \(want.debugDescription)")
    }
}

func checkPairs(_ kind: String, _ path: String, _ f: (String) -> String) {
    for line in fixtureLines(path) {
        let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let raw = unescape(parts[0])
        let want = unescape(parts.count > 1 ? parts[1] : "")
        expect(kind, raw, f(raw), want)
    }
}

func checkSwiftOnly() {
    // Pomodoro.parse reads the file the CLI writes
    let p = Pomodoro.parse("1500 300 4 1765000000\n")
    expect("parse", "valid", p.map { "\(Int($0.focus)) \(Int($0.brk)) \($0.rounds) \(Int($0.start.timeIntervalSince1970))" } ?? "nil",
           "1500 300 4 1765000000")
    for bad in ["", "1500 300 4", "0 300 4 1", "1500 -1 4 1", "1500 300 0 1", "a b c d", "1500 300 4 1 extra"] {
        expect("parse", bad, Pomodoro.parse(bad) == nil ? "nil" : "parsed", "nil")
    }
    // Every second of a 25/5x4 session: phases alternate and the end only moves forward
    let s = Pomodoro(focus: 1500, brk: 300, rounds: 4, start: Date(timeIntervalSince1970: 0))
    var lastEnd = 0.0, ok = true
    for t in stride(from: 0, to: 6900, by: 1) {
        let r = s.phase(at: Date(timeIntervalSince1970: Double(t)))
        let end = r.phaseEnd.timeIntervalSince1970
        if end < lastEnd || end <= Double(t) || r.round < 1 || r.round > 4 { ok = false; break }
        lastEnd = end
    }
    expect("phase-monotonic", "25/5x4", ok ? "ok" : "broken", "ok")

    // Update check: is the latest release newer than the running version?
    for (cand, cur, want) in [("v1.1", "1.0", true), ("1.0", "1.0", false), ("v1.0.0", "1.0", false),
                              ("v1.0.1", "1.0", true), ("v1.10", "1.9", true), ("v1.9", "1.10", false),
                              ("v2", "1.99.99", true), ("v1.2-beta", "1.1", true), ("garbage", "1.0", false)] {
        expect("newer", "\(cand) vs \(cur)", "\(FocusLockCore.isNewerVersion(cand, than: cur))", "\(want)")
    }

    // Messages attributedBody: a hand-built typedstream blob, short and with a 2-byte length
    func blob(_ text: String) -> Data {
        let utf8 = Array(text.utf8)
        var b: [UInt8] = [0x04, 0x0B] + Array("streamtyped".utf8) + [0x81, 0xE8, 0x03, 0x84, 0x01, 0x40, 0x84, 0x84, 0x84, 0x12]
        b += Array("NSAttributedString".utf8) + [0x00, 0x84, 0x84, 0x08] + Array("NSObject".utf8) + [0x00, 0x85, 0x92, 0x84, 0x84, 0x84, 0x08]
        b += Array("NSString".utf8) + [0x01, 0x94, 0x84, 0x01, 0x2B]
        if utf8.count < 0x80 { b.append(UInt8(utf8.count)) } else { b += [0x81, UInt8(utf8.count & 0xFF), UInt8(utf8.count >> 8)] }
        return Data(b + utf8 + [0x86, 0x84, 0x02, 0x69, 0x49, 0x01])
    }
    let long = String(repeating: "12345 ", count: 60) + "caf\u{E9} \u{1F600}"
    for text in ["hello", "", long] {
        expect("attributedBody", String(text.prefix(20)), FocusLockCore.attributedBodyText(blob(text)) ?? "nil", text)
    }
    for bad in [Data(), Data("streamtyped".utf8), blob("hello").prefix(40)] {
        expect("attributedBody", "bad \(bad.count) bytes", FocusLockCore.attributedBodyText(Data(bad)) ?? "nil", "nil")
    }
    checkPlans()
    checkClock()

    #if os(macOS)
    // Blobs as the system archives them (Messages uses the same format)
    for text in ["open sesame 12345", long] {
        let data = NSArchiver.archivedData(withRootObject: NSAttributedString(string: text))
        expect("attributedBody-archiver", String(text.prefix(20)), FocusLockCore.attributedBodyText(data) ?? "nil", text)
    }
    #endif
}

func checkPlans() {
    // Site rules: subdomains and paths
    let rules: [(String, String, Bool)] = [
        ("youtube.com", "https://www.youtube.com/watch?v=1", true),
        ("youtube.com", "https://m.youtube.com/", true),
        ("youtube.com", "https://notyoutube.com/", false),
        ("youtube.com/shorts", "https://www.youtube.com/shorts/abc", true),
        ("youtube.com/shorts", "https://www.youtube.com/Shorts", true),
        ("youtube.com/shorts", "https://www.youtube.com/shortsx", false),
        ("youtube.com/shorts", "https://www.youtube.com/watch", false),
        ("reddit.com/r/all", "https://old.reddit.com//r/all/top", true),
        ("example.com", "file:///Users/x/blocked.html?site=example.com", false),
        ("example.com", "not a url", false),
    ]
    for (rule, url, want) in rules {
        expect("siteRule", "\(rule) ~ \(url)", "\(FocusLockCore.siteRule(rule, matches: url))", "\(want)")
    }
    expect("hosts", "x.com", FocusLockCore.hostsEntries(forRule: "x.com").joined(separator: ","),
           "x.com,www.x.com,m.x.com,mobile.x.com,web.x.com,app.x.com")
    expect("hosts", "path", FocusLockCore.hostsEntries(forRule: "x.com/a").joined(separator: ","), "")

    // Schedules, in a fixed time zone so the test doesn't depend on the machine's
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    func at(_ s: String) -> Date {
        let f = DateFormatter(); f.calendar = cal; f.timeZone = cal.timeZone
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: s)!
    }
    func show(_ w: (start: Date, end: Date)?) -> String {
        guard let w = w else { return "none" }
        let f = DateFormatter(); f.calendar = cal; f.timeZone = cal.timeZone
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "EEE HH:mm"
        return "\(f.string(from: w.start))-\(f.string(from: w.end))"
    }
    // Dec 7 2026 is a Monday
    let weekday = FocusSchedule(id: "a", name: "Work", days: [2, 3, 4, 5, 6], start: 540, end: 720, profile: nil)
    expect("schedule", "Mon 10:00", show(weekday.window(containing: at("2026-12-07 10:00"), calendar: cal)), "Mon 09:00-Mon 12:00")
    expect("schedule", "Mon 12:00", show(weekday.window(containing: at("2026-12-07 12:00"), calendar: cal)), "none")
    expect("schedule", "Sun 10:00", show(weekday.window(containing: at("2026-12-06 10:00"), calendar: cal)), "none")
    expect("schedule", "next after Fri 13:00", show(weekday.nextWindow(after: at("2026-12-11 13:00"), calendar: cal)), "Mon 09:00-Mon 12:00")
    let night = FocusSchedule(id: "b", name: "Night", days: [1], start: 1320, end: 360, profile: nil)
    expect("schedule", "overnight Mon 01:00", show(night.window(containing: at("2026-12-07 01:00"), calendar: cal)), "Sun 22:00-Mon 06:00")
    expect("schedule", "overnight Sun 21:59", show(night.window(containing: at("2026-12-06 21:59"), calendar: cal)), "none")
    expect("schedule-length", "night", "\(night.length)", "480")
    var off = weekday; off.enabled = false
    expect("schedule", "disabled", show(off.window(containing: at("2026-12-07 10:00"), calendar: cal)), "none")
    let long = FocusSchedule(id: "c", name: "Long", days: [2], start: 0, end: 780, profile: nil)
    expect("schedule-problem", "13h", long.problem ?? "ok", "A scheduled lock can be at most 12 hours")
    // DST: Mar 8 2026 is a Sunday; 1:30-3:30 crosses the skipped hour
    let dst = FocusSchedule(id: "d", name: "DST", days: [1], start: 90, end: 210, profile: nil)
    let dw = dst.window(containing: at("2026-03-08 03:00"), calendar: cal)
    expect("schedule-dst", "length", dw.map { "\(Int($0.end.timeIntervalSince($0.start)))" } ?? "none", "3600")
    for (t, want) in [("9am", "540"), ("9:30pm", "1290"), ("12am", "0"), ("12pm", "720"), ("21:15", "1275"),
                      ("13pm", "nil"), ("9:60", "nil"), ("24:00", "nil"), ("x", "nil")] {
        expect("parseTime", t, FocusSchedule.parseTime(t).map { "\($0)" } ?? "nil", want)
    }
    for (t, want) in [("mon-fri", "2,3,4,5,6"), ("weekends", "1,7"), ("fri-mon", "1,2,6,7"), ("Mon,Wed", "2,4"),
                      ("daily", "1,2,3,4,5,6,7"), ("funday", "nil"), ("", "nil")] {
        expect("parseDays", t, FocusSchedule.parseDays(t).map { $0.map(String.init).joined(separator: ",") } ?? "nil", want)
    }
    expect("describeDays", "weekdays", FocusSchedule.describeDays([2, 3, 4, 5, 6]), "Weekdays")
    expect("describeDays", "mon wed sun", FocusSchedule.describeDays([1, 2, 4]), "Mon, Wed, Sun")

    // Emergency passes: lowering is immediate, raising waits a week, uses expire after a week
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    var pol = PassPolicy().setting(2, at: t0)
    expect("passes", "raise waits", "\(pol.remaining(at: t0))", "0")
    expect("passes", "raise due", "\(pol.remaining(at: t0.addingTimeInterval(PassPolicy.raiseDelay)))", "2")
    let t1 = t0.addingTimeInterval(PassPolicy.raiseDelay + 10)
    pol = pol.effective(at: t1)
    pol = pol.using(at: t1)!
    pol = pol.using(at: t1.addingTimeInterval(60))!
    expect("passes", "used up", pol.using(at: t1.addingTimeInterval(120)) == nil ? "nil" : "used", "nil")
    expect("passes", "comes back", "\(pol.remaining(at: t1.addingTimeInterval(PassPolicy.window + 1)))", "1")
    expect("passes", "round trip", PassPolicy.parse(pol.serialized()) == pol ? "same" : "different", "same")
    expect("passes", "lower now", "\(pol.setting(1, at: t1).effective(at: t1).perWeek)", "1")
    expect("passes", "cap", "\(PassPolicy.parse("perweek 9").perWeek)", "3")

    // Focus time leaves out Pomodoro breaks; history summary and streak
    let pom = Pomodoro(focus: 1500, brk: 300, rounds: 4, start: Date(timeIntervalSince1970: 0))
    expect("focusSeconds", "full", "\(Int(FocusLockCore.focusSeconds(start: 0, end: 6900, pomodoro: pom)))", "6000")
    expect("focusSeconds", "mid break", "\(Int(FocusLockCore.focusSeconds(start: 0, end: 1600, pomodoro: pom)))", "1500")
    expect("focusSeconds", "plain", "\(Int(FocusLockCore.focusSeconds(start: 100, end: 400, pomodoro: nil)))", "300")
    func entry(_ day: String, _ mins: Double, _ outcome: HistoryEntry.Outcome = .completed) -> HistoryEntry {
        let s = at(day).timeIntervalSince1970
        return HistoryEntry(start: s, plannedEnd: s + mins * 60, end: s + mins * 60, outcome: outcome,
                            kind: "timer", mode: "screen", label: nil, focusSeconds: mins * 60)
    }
    let hist = [entry("2026-12-05 10:00", 30), entry("2026-12-06 10:00", 60, .code), entry("2026-12-07 09:00", 45),
                entry("2026-12-01 10:00", 20)]
    let sum = FocusLockCore.summarize(hist, now: at("2026-12-07 20:00"), calendar: cal)
    expect("summary", "today", "\(Int(sum.todaySeconds))", "2700")
    expect("summary", "week", "\(Int(sum.weekSeconds))", "\(155 * 60)")
    expect("summary", "streak", "\(sum.streakDays)", "3")
    expect("summary", "completed", "\(sum.completed)/\(sum.sessions)", "3/4")
    let sum2 = FocusLockCore.summarize(hist, now: at("2026-12-08 08:00"), calendar: cal)
    expect("summary", "streak from yesterday", "\(sum2.streakDays)", "3")
    let sum3 = FocusLockCore.summarize(hist, now: at("2026-12-09 08:00"), calendar: cal)
    expect("summary", "streak broken", "\(sum3.streakDays)", "0")

    // Profiles: what each mode passes to the CLI
    var prof = FocusProfile(id: "p", name: "Study", mode: .block)
    expect("profile", "empty block", prof.problem ?? "ok", "Choose at least one app, website or category to block")
    prof.categories = ["social"]; prof.keywords = ["shorts"]; prof.network = true
    expect("profile", "args", prof.cliArguments.joined(separator: " "),
           "--block --category social --keyword shorts --network")
    expect("profile", "allSites", "\(prof.allSites.count)", "\(BlockCategory.find("social")!.sites.count)")
    let json = try! JSONEncoder().encode(prof)
    expect("profile", "codable", (try? JSONDecoder().decode(FocusProfile.self, from: json)) == prof ? "same" : "different", "same")
}

let args = CommandLine.arguments
switch args.count > 1 ? args[1] : "" {
case "check":
    let dir = args.count > 2 ? args[2] : "tests/fixtures"
    checkPairs("domain", dir + "/domains.tsv", domainResult)
    checkPairs("phrase", dir + "/phrases.tsv", FocusLockCore.normalisePhrase)
    checkPairs("site", dir + "/sites.tsv", siteResult)
    for line in fixtureLines(dir + "/pomodoro.tsv") {
        let f = line.split(separator: " ").map(String.init)
        expect("phase", f.prefix(4).joined(separator: " "), phaseResult(Array(f.prefix(4))) ?? "bad line",
               f.dropFirst(4).joined(separator: " "))
    }
    checkSwiftOnly()
    print("Swift core: \(total - failures)/\(total) passed")
    exit(failures == 0 ? 0 : 1)
case "domain", "phrase", "phase", "site":
    let mode = args[1]
    while let line = readLine(strippingNewline: true) {
        switch mode {
        case "domain": print(domainResult(unescape(line)))
        case "site": print(siteResult(unescape(line)))
        case "phrase": print(FocusLockCore.normalisePhrase(unescape(line)))
        default: print(phaseResult(line.split(separator: " ").map(String.init)) ?? "bad line")
        }
    }
default:
    FileHandle.standardError.write(Data("Usage: core-tests check [DIR] | domain | phrase | phase\n".utf8))
    exit(2)
}

func checkClock() {
    // Clock set forward: the session moves later by the jump; small steps add up; setting the
    // clock back never moves it earlier; a new boot starts over.
    let a0 = ClockAnchor(wall: 1000, mono: 50, boot: "A")
    func run(_ a: ClockAnchor?, _ wall: Double, _ mono: Double, _ boot: String = "A") -> (Int, ClockAnchor) {
        let r = FocusLockCore.clockShift(a, wall: wall, mono: mono, boot: boot)
        return (r.shift, r.anchor)
    }
    var (s, a) = run(a0, 1010, 60)
    expect("clock", "in step", "\(s)", "0")
    (s, a) = run(a, 1010 + 3600, 60)
    expect("clock", "set forward 1h", "\(s)", "3600")
    (s, a) = run(a, 1020 + 3600, 70)
    expect("clock", "then in step", "\(s)", "0")
    (s, a) = run(a, 1020, 70)
    expect("clock", "set back", "\(s)", "0")
    (s, a) = run(a, 1020 + 3600, 70)
    expect("clock", "forward again to where it was", "\(s)", "0")
    var b = a0, total = 0
    for i in 1...10 {   // ten 10-second steps
        let r = FocusLockCore.clockShift(b, wall: 1000 + Double(i) * 10, mono: 50, boot: "A")
        total += r.shift; b = r.anchor
    }
    expect("clock", "small steps add up", total >= 70 ? "moved" : "\(total)", "moved")
    (s, a) = run(a0, 99999, 10, "B")
    expect("clock", "new boot", "\(s) \(a.boot) \(Int(a.maxOffset))", "0 B 0")
    let round = ClockAnchor(a0.dictionary)
    expect("clock", "dictionary", round == a0 ? "same" : "different", "same")

    expect("shift", "end", FocusLockCore.shiftEndFile("1000\n", by: 60) ?? "nil", "1060\n")
    expect("shift", "bad end", FocusLockCore.shiftEndFile("x", by: 60) ?? "nil", "nil")
    expect("shift", "pomodoro", FocusLockCore.shiftPomodoroFile("1500 300 4 1000\n", by: 60) ?? "nil", "1500 300 4 1060\n")
    expect("shift", "netblock",
           FocusLockCore.shiftNetblockRequest("session 5\nend 1000\npomodoro 1500 300 4 900\nhost a.com\n", endBy: 60, startBy: 60),
           "session 5\nend 1060\npomodoro 1500 300 4 960\nhost a.com\n")
    expect("shift", "netblock end only",
           FocusLockCore.shiftNetblockRequest("session 5\nend 1000\n", endBy: 900, startBy: 0), "session 5\nend 1900\n")

    // Extending: up to 12 hours from now, at least a minute
    expect("extend", "15 min", "\(FocusLockCore.extensionAllowed(end: 2000, now: 1000, wanted: 900) ?? -1)", "900")
    expect("extend", "capped", "\(FocusLockCore.extensionAllowed(end: 1000 + 43000, now: 1000, wanted: 900) ?? -1)", "200")
    expect("extend", "full", "\(FocusLockCore.extensionAllowed(end: 1000 + 43170, now: 1000, wanted: 900) ?? -1)", "-1")
    expect("extend", "ended", "\(FocusLockCore.extensionAllowed(end: 900, now: 1000, wanted: 900) ?? -1)", "-1")
}
