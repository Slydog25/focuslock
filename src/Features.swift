// Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
// Files and system glue for profiles, schedules, history, emergency passes, start/end hooks and the
// system-wide website blocker. The pure logic is in Plans.swift.
import AppKit
import Foundation
import Darwin

let profilesFile = supportDir.appendingPathComponent("profiles.json")
let schedulesFile = supportDir.appendingPathComponent("schedules.json")
let historyFile = supportDir.appendingPathComponent("history.jsonl")
let passesFile = supportDir.appendingPathComponent("passes")
let sessionInfoFile = supportDir.appendingPathComponent("sessioninfo")
let netblockRequestFile = supportDir.appendingPathComponent("netblock")
let netblockUnlockFile = supportDir.appendingPathComponent("netblock-unlock")
let hooksDir = supportDir.appendingPathComponent("hooks", isDirectory: true)
let schedulerPlist = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/LaunchAgents/com.focuslock.scheduler.plist")

/// True while a lock's session is due (from the end file or the lock's own saved copy).
var lockIsActive: Bool {
    if CodeCustody.sessionActive { return true }
    guard let s = try? String(contentsOf: stateFile, encoding: .utf8),
          let t = TimeInterval(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
    return Date(timeIntervalSince1970: t) > Date()
}

private func writeAtomically(_ text: String, to url: URL) throws {
    ensureSupportDir()
    try text.write(to: url, atomically: true, encoding: .utf8)
}

// MARK: - Stores

enum FeatureError: LocalizedError {
    case lockActive
    case invalid(String)
    var errorDescription: String? {
        switch self {
        case .lockActive: return "Can't change this while a lock is running"
        case .invalid(let s): return s
        }
    }
}

enum ProfileStore {
    static func load() -> [FocusProfile] {
        guard let data = try? Data(contentsOf: profilesFile),
              let list = try? JSONDecoder().decode([FocusProfile].self, from: data) else { return [] }
        return list
    }

    static func save(_ list: [FocusProfile]) throws {
        guard !lockIsActive else { throw FeatureError.lockActive }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try writeAtomically(String(decoding: try enc.encode(list), as: UTF8.self) + "\n", to: profilesFile)
    }

    static func find(_ key: String, in list: [FocusProfile] = load()) -> FocusProfile? {
        list.first { $0.id == key } ?? list.first { $0.name.lowercased() == key.lowercased() }
    }
}

enum ScheduleStore {
    static func load() -> [FocusSchedule] {
        guard let data = try? Data(contentsOf: schedulesFile),
              let list = try? JSONDecoder().decode([FocusSchedule].self, from: data) else { return [] }
        return list
    }

    static func save(_ list: [FocusSchedule]) throws {
        guard !lockIsActive else { throw FeatureError.lockActive }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try writeAtomically(String(decoding: try enc.encode(list), as: UTF8.self) + "\n", to: schedulesFile)
        Scheduler.syncAgent(list)
    }

    static func find(_ key: String, in list: [FocusSchedule] = load()) -> FocusSchedule? {
        list.first { $0.id == key } ?? list.first { $0.name.lowercased() == key.lowercased() }
    }

    /// The next scheduled lock after `now` across all schedules.
    static func next(after now: Date = Date()) -> (schedule: FocusSchedule, start: Date, end: Date)? {
        var best: (FocusSchedule, Date, Date)?
        for s in load() {
            guard let w = s.nextWindow(after: now, calendar: .current) else { continue }
            if best == nil || w.start < best!.1 { best = (s, w.start, w.end) }
        }
        return best.map { (schedule: $0.0, start: $0.1, end: $0.2) }
    }
}

enum HistoryStore {
    static func load() -> [HistoryEntry] {
        guard let text = try? String(contentsOf: historyFile, encoding: .utf8) else { return [] }
        let dec = JSONDecoder()
        return text.split(whereSeparator: \.isNewline).compactMap {
            try? dec.decode(HistoryEntry.self, from: Data($0.utf8))
        }
    }

    static func append(_ e: HistoryEntry) {
        guard let data = try? JSONEncoder().encode(e) else { return }
        ensureSupportDir()
        let line = String(decoding: data, as: UTF8.self) + "\n"
        if let h = try? FileHandle(forWritingTo: historyFile) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? line.write(to: historyFile, atomically: true, encoding: .utf8)
        }
    }

    /// Adds a reflection to the most recent session.
    static func rateLast(_ rating: Int, note: String?) throws {
        var list = load()
        guard !list.isEmpty else { throw FeatureError.invalid("No sessions yet") }
        list[list.count - 1].rating = min(max(rating, 1), 3)
        if let n = note?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { list[list.count - 1].note = String(n.prefix(500)) }
        let enc = JSONEncoder()
        let text = list.compactMap { try? enc.encode($0) }.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n") + "\n"
        try writeAtomically(text, to: historyFile)
    }

    static func clear() { try? FileManager.default.removeItem(at: historyFile) }
}

/// What the CLI recorded about how a lock started: "kind", "mode" and "label" lines.
struct SessionInfo {
    var kind = "timer"
    var mode = "screen"
    var label: String?

    static func parse(_ text: String?) -> SessionInfo {
        var info = SessionInfo()
        for line in (text ?? "").split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "kind": info.kind = parts[1]
            case "mode": info.mode = parts[1]
            case "label": info.label = String(parts[1].prefix(80))
            default: continue
            }
        }
        return info
    }
}

enum SessionRecorder {
    /// Records a finished session. `files` is the session's own copy of its files.
    static func record(files: [String: String], start: Date, end: Date, outcome: HistoryEntry.Outcome) {
        let defaults = UserDefaults.standard
        let attempts = defaults.integer(forKey: "sessionAttempts")
        defaults.removeObject(forKey: "sessionAttempts")
        let planned = files[stateFile.path].flatMap { TimeInterval($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            ?? end.timeIntervalSince1970
        let actualEnd = min(end.timeIntervalSince1970, planned)
        let info = SessionInfo.parse(files[sessionInfoFile.path])
        let pom = files[pomodoroFile.path].flatMap(Pomodoro.parse)
        var kind = info.kind
        if pom != nil && kind == "timer" { kind = "pomodoro" }
        var mode = info.mode
        if let li = files[lockInFile.path].flatMap(LockIn.parse) { mode = li.blockMode ? "block" : "allow" }
        let s = start.timeIntervalSince1970
        guard actualEnd > s else { return }
        HistoryStore.append(HistoryEntry(
            start: s.rounded(), plannedEnd: planned, end: actualEnd.rounded(), outcome: outcome,
            kind: kind, mode: mode, label: info.label,
            focusSeconds: FocusLockCore.focusSeconds(start: s, end: actualEnd, pomodoro: pom).rounded(),
            attempts: attempts))
    }
}

enum PassStore {
    static func load() -> PassPolicy {
        PassPolicy.parse((try? String(contentsOf: passesFile, encoding: .utf8)) ?? "")
    }

    static func save(_ p: PassPolicy) throws {
        try writeAtomically(p.serialized(), to: passesFile)
    }

    static func set(_ count: Int) throws -> PassPolicy {
        guard !lockIsActive else { throw FeatureError.lockActive }
        let p = load().setting(count, at: Date())
        try save(p)
        return p
    }

    /// "1 pass left this week", "No passes left until Thu 3:00 PM", or nil when passes are off.
    static func describe(_ p: PassPolicy, now: Date = Date()) -> String? {
        let e = p.effective(at: now)
        guard e.perWeek > 0 else { return nil }
        let left = p.remaining(at: now)
        if left > 0 { return left == 1 ? "1 emergency pass left this week" : "\(left) emergency passes left this week" }
        if let back = p.nextReturn(at: now) {
            let f = DateFormatter()
            f.dateFormat = "EEE h:mm a"
            return "No emergency passes left until \(f.string(from: back))"
        }
        return "No emergency passes left"
    }
}

// MARK: - Detached processes and hooks

/// Starts a process in its own session, so it outlives this one (launchd stops the lock's whole
/// process group when the lock exits).
@discardableResult
func spawnDetached(_ path: String, _ args: [String], env extra: [String: String] = [:]) -> Bool {
    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    defer { posix_spawnattr_destroy(&attr) }
    posix_spawnattr_setflags(&attr, Int16(0x0400))   // POSIX_SPAWN_SETSID
    let argv: [UnsafeMutablePointer<CChar>?] = ([path] + args).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    var envDict = ProcessInfo.processInfo.environment
    for (k, v) in extra { envDict[k] = v }
    let envp: [UnsafeMutablePointer<CChar>?] = envDict.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { envp.forEach { free($0) } }
    var pid: pid_t = 0
    return posix_spawn(&pid, path, nil, &attr, argv, envp) == 0
}

/// Runs ~/Library/Application Support/FocusLock/hooks/<name> if it's an executable file.
/// The CLI runs the "start" hook; the lock runs "end".
enum Hooks {
    static func run(_ name: String, env: [String: String]) {
        let url = hooksDir.appendingPathComponent(name)
        guard FileManager.default.isExecutableFile(atPath: url.path) else { return }
        let ok = spawnDetached(url.path, [], env: env)
        flLog("hook \(name): \(ok ? "started" : "failed")")
    }
}

// MARK: - Blocked page

enum BlockedPage {
    /// The page shown in place of a blocked site. Safari won't load file URLs set from AppleScript,
    /// so it goes in a data: URL, with the site and end time filled in (no script needed).
    static func html(site: String, until: String) -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        let name = site.isEmpty ? "This site" : esc(site)
        return """
        <!DOCTYPE html><html><head><meta charset="utf-8"><title>Blocked by FocusLock</title>
        <style>
        body{margin:0;height:100vh;display:flex;align-items:center;justify-content:center;
        font:15px -apple-system,BlinkMacSystemFont,sans-serif;color:#f2f2f7;
        background:radial-gradient(circle at 30% 20%,#2b2f4a,#12131c 70%)}
        .c{text-align:center;max-width:440px;padding:40px}
        .i{width:56px;height:56px;margin:0 auto 22px;border-radius:50%;display:flex;align-items:center;
        justify-content:center;background:rgba(142,140,247,.16);color:#b9b7ff;font-size:26px}
        h1{font-size:26px;font-weight:600;margin:0 0 10px;letter-spacing:-.3px}
        p{color:rgba(242,242,247,.65);line-height:1.5;margin:0}
        b{color:#d6d5ff;font-weight:500}
        </style></head><body><div class="c"><div class="i">&#9673;</div>
        <h1>Stay focused</h1><p><b>\(name)</b> is blocked by FocusLock until \(esc(until)).</p>
        </div></body></html>
        """
    }

    static func url(site: String, until: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: " -_.!~*()")
        allowed = allowed.intersection(CharacterSet(charactersIn: Unicode.Scalar(0x20)!..<Unicode.Scalar(0x7F)!))
        // Percent-encoded, so no quote or backslash can end the AppleScript string it's put in
        let body = html(site: site, until: f.string(from: until))
            .addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return "data:text/html;charset=utf-8," + body.replacingOccurrences(of: " ", with: "%20")
    }

    /// "Blocking Discord, 25 websites and 2 keywords".
    static func describe(_ li: LockIn) -> String {
        var parts: [String] = []
        let names = li.apps.prefix(2).map { id -> String in
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return id }
            let n = FileManager.default.displayName(atPath: url.path)
            return n.hasSuffix(".app") ? String(n.dropLast(4)) : n
        }
        if li.apps.count > 2 { parts.append("\(li.apps.count) apps") } else { parts += names }
        if li.domains.count == 1 { parts.append(li.domains[0]) }
        if li.domains.count > 1 { parts.append("\(li.domains.count) websites") }
        if li.keywords.count == 1 { parts.append("1 keyword") }
        if li.keywords.count > 1 { parts.append("\(li.keywords.count) keywords") }
        guard !parts.isEmpty else { return "Blocking" }
        let joined = parts.count == 1 ? parts[0]
            : parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
        return "Blocking " + joined
    }
}

// MARK: - System-wide website blocking

enum NetBlock {
    static let label = "com.focuslock.netblock"
    static let helperPath = "/Library/PrivilegedHelperTools/com.focuslock.netblock"
    static let daemonPlist = "/Library/LaunchDaemons/com.focuslock.netblock.plist"

    enum Status { case notInstalled, needsUpdate, installed }

    static var bundledHelper: URL? { Bundle.main.url(forResource: "focuslock-netblock", withExtension: nil) }

    static var status: Status {
        let fm = FileManager.default
        guard fm.fileExists(atPath: helperPath), fm.fileExists(atPath: daemonPlist) else { return .notInstalled }
        if let b = bundledHelper, let a = try? Data(contentsOf: b), let c = try? Data(contentsOf: URL(fileURLWithPath: helperPath)),
           a != c { return .needsUpdate }
        return .installed
    }

    /// Asks for an administrator password and installs (or updates) the helper.
    static func install() -> String? {
        guard let helper = bundledHelper else { return "The helper is missing from the app bundle" }
        let res = helper.deletingLastPathComponent().path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let cmd = ["/bin/zsh", helper.path, "install", res, home, String(getuid())].map(shellQuote).joined(separator: " ")
        return runAsAdmin(cmd, prompt: "FocusLock wants to install its website blocker, which blocks sites in every browser during a lock.")
    }

    static func uninstall() -> String? {
        guard FileManager.default.fileExists(atPath: helperPath) else { return nil }
        let cmd = ["/bin/zsh", helperPath, "uninstall"].map(shellQuote).joined(separator: " ")
        return runAsAdmin(cmd, prompt: "FocusLock wants to remove its website blocker.")
    }

    /// Hands the helper the code or phrase that ended the lock (or "pass"), so it lifts the block.
    static func sendUnlock(_ token: String) {
        guard FileManager.default.fileExists(atPath: netblockRequestFile.path) || status != .notInstalled else { return }
        let old = umask(0o077)
        try? (token + "\n").write(to: netblockUnlockFile, atomically: true, encoding: .utf8)
        umask(old)
    }

    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Runs a shell command as root through the standard password prompt. Returns an error message, or nil.
    static func runAsAdmin(_ command: String, prompt: String) -> String? {
        let esc: (String) -> String = { $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        let source = "do shell script \"\(esc(command))\" with prompt \"\(esc(prompt))\" with administrator privileges"
        var err: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return "Couldn't prepare the request" }
        script.executeAndReturnError(&err)
        if let err = err {
            if (err[NSAppleScript.errorNumber] as? Int) == -128 { return "Cancelled" }
            return (err[NSAppleScript.errorMessage] as? String) ?? "Failed"
        }
        return nil
    }
}

// MARK: - Scheduler

/// Starts scheduled locks. A LaunchAgent runs `FocusLock --scheduler` every 30 seconds while any
/// schedule is on. Each window starts at most once, so ending a scheduled lock with the code (or a
/// pass) doesn't start it again; a window that's already under way when the Mac wakes still starts,
/// for the time that's left.
enum Scheduler {
    static let agentLabel = "com.focuslock.scheduler"
    static let lastKey = "scheduleLastStarted"

    static var cliPath: String {
        Bundle.main.url(forResource: "focuslock", withExtension: nil)?.path
            ?? (Bundle.main.bundlePath + "/Contents/Resources/focuslock")
    }

    static func tick(now: Date = Date()) {
        guard !lockIsActive else { return }
        let profiles = ProfileStore.load()
        let defaults = UserDefaults.standard
        for s in ScheduleStore.load() {
            guard let w = s.window(containing: now, calendar: .current) else { continue }
            let left = Int(w.end.timeIntervalSince(now))
            guard left >= 60 else { continue }
            let key = "\(s.id)@\(Int(w.start.timeIntervalSince1970))"
            if defaults.string(forKey: lastKey) == key { continue }
            var args = ["start", "\(left)s"]
            if let pid = s.profile {
                guard let p = ProfileStore.find(pid, in: profiles), p.problem == nil else {
                    flLog("scheduler: \(s.name): its profile is missing or incomplete")
                    defaults.set(key, forKey: lastKey)
                    continue
                }
                args += p.cliArguments
            }
            args += ["--kind", "schedule", "--label", s.name]
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
            proc.arguments = [cliPath] + args
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            do { try proc.run() } catch { flLog("scheduler: couldn't run the CLI: \(error)"); return }
            proc.waitUntilExit()
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            flLog("scheduler: \(s.name) -> \(proc.terminationStatus) \(out)")
            if proc.terminationStatus == 0 {
                defaults.set(key, forKey: lastKey)
                return
            }
        }
    }

    /// Installs the agent while any schedule is on, removes it otherwise.
    static func syncAgent(_ list: [FocusSchedule]) {
        let wanted = list.contains { $0.enabled && $0.problem == nil }
        let uid = getuid()
        let fm = FileManager.default
        if wanted {
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
              <key>Label</key><string>\(agentLabel)</string>
              <key>ProgramArguments</key><array><string>\(xmlEscape(Bundle.main.executablePath ?? ""))</string><string>--scheduler</string></array>
              <key>StartInterval</key><integer>30</integer>
              <key>RunAtLoad</key><true/>
              <key>LimitLoadToSessionType</key><string>Aqua</string>
            </dict></plist>
            """
            let current = try? String(contentsOf: schedulerPlist, encoding: .utf8)
            if current != plist {
                try? fm.createDirectory(at: schedulerPlist.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? plist.write(to: schedulerPlist, atomically: true, encoding: .utf8)
                launchctl(["bootout", "gui/\(uid)/\(agentLabel)"])
                launchctl(["bootstrap", "gui/\(uid)", schedulerPlist.path])
            } else if !launchctl(["print", "gui/\(uid)/\(agentLabel)"]) {
                launchctl(["bootstrap", "gui/\(uid)", schedulerPlist.path])
            }
        } else if fm.fileExists(atPath: schedulerPlist.path) {
            launchctl(["bootout", "gui/\(uid)/\(agentLabel)"])
            try? fm.removeItem(at: schedulerPlist)
        }
    }

    @discardableResult
    static func launchctl(_ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}

// MARK: - Apps by name

enum AppLookup {
    /// A bundle id from a bundle id, an app name ("Notes") or an .app path.
    static func bundleID(for input: String) -> String? {
        let fm = FileManager.default
        if input.hasSuffix(".app"), fm.fileExists(atPath: input) { return Bundle(path: input)?.bundleIdentifier }
        if input.contains("."), NSWorkspace.shared.urlForApplication(withBundleIdentifier: input) != nil { return input }
        let name = input.hasSuffix(".app") ? input : input + ".app"
        let dirs = ["/Applications", fm.homeDirectoryForCurrentUser.path + "/Applications",
                    "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities"]
        for d in dirs {
            let p = d + "/" + name
            if fm.fileExists(atPath: p), let id = Bundle(path: p)?.bundleIdentifier { return id }
            // Case-insensitive match
            if let items = try? fm.contentsOfDirectory(atPath: d),
               let hit = items.first(where: { $0.lowercased() == name.lowercased() }),
               let id = Bundle(path: d + "/" + hit)?.bundleIdentifier { return id }
        }
        // Known ids from the block categories, even if the app isn't installed
        if input.contains("."), BlockCategory.all.contains(where: { $0.apps.contains(input) }) { return input }
        return nil
    }

    static func name(for bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        let n = FileManager.default.displayName(atPath: url.path)
        return n.hasSuffix(".app") ? String(n.dropLast(4)) : n
    }
}

// MARK: - Command line

/// `FocusLock --cli ...`: the parts of the `focuslock` command that work on JSON files.
enum FeatureCLI {
    static func fail(_ msg: String) -> Never {
        FileHandle.standardError.write(Data((msg + "\n").utf8))
        exit(1)
    }

    static func run(_ args: [String]) -> Never {
        var a = args
        guard !a.isEmpty else { fail("Missing command") }
        let cmd = a.removeFirst()
        do {
            switch cmd {
            case "profile": try profile(a)
            case "profile-args":
                guard let key = a.first, let p = ProfileStore.find(key) else { fail("No profile named \(a.first ?? "")") }
                if let problem = p.problem { fail("Profile \(p.name): \(problem)") }
                print("mode \(p.mode.rawValue)")
                for x in p.cliArguments { print(x) }
            case "schedule": try schedule(a)
            case "history": history(a)
            case "reflect":
                guard let r = a.first.flatMap(Int.init), (1...3).contains(r) else {
                    fail("Usage: focuslock reflect 1|2|3 [NOTE]  (1 distracted, 2 mixed, 3 focused)")
                }
                try HistoryStore.rateLast(r, note: a.dropFirst().joined(separator: " "))
                print("Saved")
            case "passes": try passes(a)
            case "category":   // used by the CLI: a category's sites and apps
                guard let c = a.first.flatMap(BlockCategory.find) else {
                    fail("Unknown category: \(a.first ?? "") (try \(BlockCategory.all.map(\.id).joined(separator: ", ")))")
                }
                for x in c.sites { print("site \(x)") }
                for x in c.apps where NSWorkspace.shared.urlForApplication(withBundleIdentifier: x) != nil { print("app \(x)") }
            case "categories":
                for c in BlockCategory.all { print("\(c.id): \(c.name) (\(c.sites.count) sites)") }
            case "pass-allowance":   // used by the CLI when it starts a lock
                print(PassStore.load().effective(at: Date()).perWeek)
            case "netblock": netblock(a)
            case "scheduler": Scheduler.tick()
            default: fail("Unknown command: \(cmd)")
            }
        } catch {
            fail(error.localizedDescription)
        }
        exit(0)
    }

    /// Splits "--flag value" options; flags in `bare` take no value.
    static func options(_ args: [String], bare: Set<String>) -> (rest: [String], opts: [(String, String)]) {
        var rest: [String] = [], opts: [(String, String)] = []
        var i = 0
        while i < args.count {
            let x = args[i]
            if x.hasPrefix("--") {
                if bare.contains(x) { opts.append((x, "")); i += 1; continue }
                guard i + 1 < args.count else { fail("Missing value for \(x)") }
                opts.append((x, args[i + 1])); i += 2
            } else {
                rest.append(x); i += 1
            }
        }
        return (rest, opts)
    }

    static func profile(_ args: [String]) throws {
        var list = ProfileStore.load()
        let sub = args.first ?? "list"
        switch sub {
        case "list":
            if list.isEmpty { print("No profiles. Add one: focuslock profile add NAME --block --category social"); return }
            for p in list { print(describe(p)) }
        case "add":
            let (rest, opts) = options(Array(args.dropFirst()), bare: ["--block", "--allow", "--screen", "--network"])
            guard let name = rest.first, rest.count == 1 else { fail("Usage: focuslock profile add NAME [--block|--allow|--screen] [--app APP] [--site SITE] [--category NAME] [--keyword WORD] [--network]") }
            var p = FocusProfile(id: ProfileStore.find(name, in: list)?.id ?? UUID().uuidString, name: name, mode: .allow)
            if opts.contains(where: { $0.0 == "--block" }) { p.mode = .block }
            if opts.contains(where: { $0.0 == "--screen" }) { p.mode = .screen }
            for (k, v) in opts {
                switch k {
                case "--app":
                    guard let id = AppLookup.bundleID(for: v) else { fail("Can't find app: \(v)") }
                    if id == Bundle.main.bundleIdentifier { fail("Pick an app other than FocusLock") }
                    if !p.apps.contains(id) { p.apps.append(id) }
                case "--site":
                    guard let s = FocusLockCore.normaliseSite(v) else { fail("Invalid website: \(v)") }
                    if !p.sites.contains(s) { p.sites.append(s) }
                case "--category":
                    guard let c = BlockCategory.find(v) else {
                        fail("Unknown category: \(v) (try \(BlockCategory.all.map(\.id).joined(separator: ", ")))")
                    }
                    if !p.categories.contains(c.id) { p.categories.append(c.id) }
                case "--keyword":
                    let k = v.lowercased().trimmingCharacters(in: .whitespaces)
                    guard k.count >= 3 else { fail("Keywords need at least 3 characters") }
                    if !p.keywords.contains(k) { p.keywords.append(k) }
                case "--network": p.network = true
                default: break
                }
            }
            if p.mode != .block && (!p.categories.isEmpty || !p.keywords.isEmpty || p.network) {
                fail("--category, --keyword and --network need --block")
            }
            if let problem = p.problem { fail(problem) }
            list.removeAll { $0.id == p.id }
            list.append(p)
            try ProfileStore.save(list)
            print("Saved: " + describe(p))
            if p.network && NetBlock.status == .notInstalled {
                print("Blocking in every browser needs the website blocker: focuslock netblock install")
            }
        case "remove":
            guard let key = args.dropFirst().first, let p = ProfileStore.find(key, in: list) else { fail("No profile named \(args.dropFirst().first ?? "")") }
            let used = ScheduleStore.load().filter { $0.profile == p.id }
            if !used.isEmpty { fail("\(p.name) is used by schedule \(used[0].name); remove or change that first") }
            list.removeAll { $0.id == p.id }
            try ProfileStore.save(list)
            print("Removed \(p.name)")
        default:
            fail("Usage: focuslock profile list|add|remove")
        }
    }

    static func describe(_ p: FocusProfile) -> String {
        switch p.mode {
        case .screen: return "\(p.name): whole screen"
        case .allow:
            var s = "\(p.name): only " + p.apps.map(AppLookup.name).joined(separator: ", ")
            if !p.sites.isEmpty { s += " (" + p.sites.joined(separator: ", ") + ")" }
            return s
        case .block:
            var parts: [String] = []
            if !p.apps.isEmpty { parts.append(p.apps.map(AppLookup.name).joined(separator: ", ")) }
            if !p.categories.isEmpty { parts.append(p.categories.compactMap { BlockCategory.find($0)?.name.lowercased() }.joined(separator: ", ")) }
            if !p.sites.isEmpty { parts.append(p.sites.joined(separator: ", ")) }
            if !p.keywords.isEmpty { parts.append("keywords " + p.keywords.joined(separator: ", ")) }
            return "\(p.name): block " + parts.joined(separator: "; ") + (p.network ? " (every browser)" : "")
        }
    }

    static func schedule(_ args: [String]) throws {
        var list = ScheduleStore.load()
        let sub = args.first ?? "list"
        switch sub {
        case "list":
            if list.isEmpty { print("No schedules. Add one: focuslock schedule add NAME --days mon-fri --from 9am --to 12pm [--profile NAME]"); return }
            let profiles = ProfileStore.load()
            for s in list { print(describe(s, profiles: profiles)) }
            if let n = ScheduleStore.next() {
                let f = DateFormatter(); f.dateFormat = "EEE MMM d, h:mm a"
                print("Next: \(n.schedule.name), \(f.string(from: n.start))")
            }
        case "add":
            let (rest, opts) = options(Array(args.dropFirst()), bare: [])
            guard let name = rest.first, rest.count == 1 else { fail("Usage: focuslock schedule add NAME --days mon-fri --from 9am --to 12pm [--profile NAME]") }
            var days: [Int]?, from: Int?, to: Int?, profile: String?
            for (k, v) in opts {
                switch k {
                case "--days": days = FocusSchedule.parseDays(v); if days == nil { fail("Invalid days: \(v) (try mon-fri, weekends, daily, mon,wed,fri)") }
                case "--from": from = FocusSchedule.parseTime(v); if from == nil { fail("Invalid time: \(v)") }
                case "--to": to = FocusSchedule.parseTime(v); if to == nil { fail("Invalid time: \(v)") }
                case "--profile":
                    guard let p = ProfileStore.find(v) else { fail("No profile named \(v)") }
                    profile = p.id
                default: fail("Unknown option: \(k)")
                }
            }
            guard let f = from, let t = to else { fail("Give --from and --to") }
            let s = FocusSchedule(id: ScheduleStore.find(name, in: list)?.id ?? UUID().uuidString, name: name,
                                  days: days ?? [2, 3, 4, 5, 6], start: f, end: t, profile: profile, enabled: true)
            if let problem = s.problem { fail(problem) }
            list.removeAll { $0.id == s.id }
            list.append(s)
            try ScheduleStore.save(list)
            print("Saved: " + describe(s, profiles: ProfileStore.load()))
        case "remove", "on", "off":
            guard let key = args.dropFirst().first, let s = ScheduleStore.find(key, in: list) else { fail("No schedule named \(args.dropFirst().first ?? "")") }
            if sub == "remove" {
                list.removeAll { $0.id == s.id }
            } else if let i = list.firstIndex(where: { $0.id == s.id }) {
                list[i].enabled = sub == "on"
            }
            try ScheduleStore.save(list)
            print(sub == "remove" ? "Removed \(s.name)" : "\(s.name) turned \(sub)")
        default:
            fail("Usage: focuslock schedule list|add|remove|on|off")
        }
    }

    static func describe(_ s: FocusSchedule, profiles: [FocusProfile]) -> String {
        let what = s.profile.flatMap { ProfileStore.find($0, in: profiles)?.name } ?? "whole screen"
        return "\(s.name): \(FocusSchedule.describeDays(s.days)) \(FocusSchedule.describeTime(s.start))-\(FocusSchedule.describeTime(s.end)), \(what)\(s.enabled ? "" : " (off)")"
    }

    static func history(_ args: [String]) {
        let list = HistoryStore.load()
        if args.first == "clear" {
            HistoryStore.clear(); print("History cleared"); return
        }
        let sum = FocusLockCore.summarize(list, now: Date(), calendar: .current)
        print("Today: \(FocusLockCore.describeSpan(sum.todaySeconds))   Last 7 days: \(FocusLockCore.describeSpan(sum.weekSeconds))   Streak: \(sum.streakDays) day\(sum.streakDays == 1 ? "" : "s")")
        print("Sessions: \(sum.sessions), \(sum.completed) ran to the end")
        let f = DateFormatter(); f.dateFormat = "EEE MMM d h:mm a"
        let n = args.first == "--all" ? list.count : 10
        for e in list.suffix(n).reversed() {
            let how: String
            switch e.outcome {
            case .completed: how = "completed"
            case .code: how = "ended with the code"
            case .text: how = "ended by text"
            case .pass: how = "ended with a pass"
            }
            var line = "\(f.string(from: Date(timeIntervalSince1970: e.start)))  \(FocusLockCore.describeSpan(e.focusSeconds))  \(e.label ?? e.kind), \(how)"
            if e.attempts > 0 { line += ", \(e.attempts) blocked" }
            if let r = e.rating { line += ", felt " + ["distracted", "mixed", "focused"][r - 1] }
            print(line)
        }
    }

    static func passes(_ args: [String]) throws {
        if let v = args.first {
            guard let n = Int(v), (0...PassPolicy.maxPerWeek).contains(n) else { fail("Passes per week: 0 to \(PassPolicy.maxPerWeek)") }
            let p = try PassStore.set(n)
            if let pend = p.pending {
                let f = DateFormatter(); f.dateFormat = "EEE MMM d h:mm a"
                print("\(pend.count) passes a week from \(f.string(from: Date(timeIntervalSince1970: pend.from))). Raising the allowance takes a week.")
            } else {
                print(n == 0 ? "Emergency passes off" : "\(n) emergency pass\(n == 1 ? "" : "es") a week")
            }
            return
        }
        let p = PassStore.load()
        print(PassStore.describe(p) ?? "Emergency passes are off. Turn on: focuslock passes 1")
    }

    static func netblock(_ args: [String]) {
        switch args.first ?? "status" {
        case "status":
            switch NetBlock.status {
            case .installed: print("Website blocker installed")
            case .needsUpdate: print("Website blocker installed, update available: focuslock netblock install")
            case .notInstalled: print("Website blocker not installed: focuslock netblock install")
            }
        case "install":
            if let e = NetBlock.install() { fail(e) }
            print("Website blocker installed")
        case "uninstall":
            if let e = NetBlock.uninstall() { fail(e) }
            print("Website blocker removed")
        default: fail("Usage: focuslock netblock status|install|uninstall")
        }
    }
}
