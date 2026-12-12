// Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
// The running lock's own record of its session, so a lock can't be ended or softened by editing
// the files in Application Support (or by reading the code from passcode.txt) during a Pomodoro
// break or lock-in mode, when Finder and Terminal can be used.
import Foundation
import Security
import Darwin

/// The session as the lock saw it when it started: the contents of each file that defines it.
/// While the lock runs it puts these files back whenever they're deleted or changed. A copy lives
/// in the app's preferences, so a lock that's killed and restarted by launchd still enforces the
/// original session rather than whatever is on disk by then.
@MainActor
final class SessionGuard {
    /// Files that define a session. A file missing from `files` must stay missing (adding a
    /// pomodoro or lockin file would soften a full lock; adding a text phrase would add a way out).
    /// Profiles, schedules and the pass allowance are guarded too, so they can't be loosened
    /// during the lock (to soften the next scheduled lock, or raise the passes on the spot).
    static let guardedFiles: [URL] = [stateFile, pomodoroFile, lockInFile, hashFile, textPhraseFile, agentPlist,
                                      sessionInfoFile, netblockRequestFile, profilesFile, schedulesFile, passesFile]

    /// Requests from `focuslock unlock`: the code typed, checked here against the session's hash
    static let unlockRequestFile = supportDir.appendingPathComponent("unlock-request")

    private enum Key {
        static let files = "sessionFiles"            // [path: contents]
        static let end = "sessionEnd"                // epoch seconds, also read by the CLI
        static let start = "sessionStart"            // epoch seconds
        static let passcodeHash = "sessionPasscodeHash"  // read by the CLI when the lock isn't running
        static let clock = "sessionClock"            // ClockAnchor: catches the clock being set forward
    }

    /// `focuslock extend`: seconds to add, read by the running lock
    static let extendRequestFile = supportDir.appendingPathComponent("extend-request")

    private(set) var files: [String: String]
    private(set) var start: Date

    private init(files: [String: String], start: Date) {
        self.files = files
        self.start = start
    }

    var end: Date {
        Date(timeIntervalSince1970: TimeInterval(Self.epoch(files[stateFile.path]) ?? 0))
    }
    var pomodoro: Pomodoro? { files[pomodoroFile.path].flatMap(Pomodoro.parse) }
    var lockIn: LockIn? { files[lockInFile.path].flatMap(LockIn.parse) }
    var passcodeHash: String? { Self.hash(files[hashFile.path]) }
    var textHash: String? { Self.hash(files[textPhraseFile.path]) }

    private static func epoch(_ s: String?) -> Int? {
        s.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
    private static func hash(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !t.isEmpty else { return nil }
        return t
    }

    private static func readDisk() -> [String: String] {
        var out: [String: String] = [:]
        for url in guardedFiles {
            if let s = try? String(contentsOf: url, encoding: .utf8) { out[url.path] = s }
        }
        return out
    }

    /// The session to enforce, or nil if no lock is due. A saved session that hasn't ended wins
    /// over the files on disk, except that a later end time on disk is kept (a lock can only grow).
    static func establish() -> SessionGuard? {
        let now = Int(Date().timeIntervalSince1970)
        let disk = readDisk()
        let defaults = UserDefaults.standard
        var saved = defaults.dictionary(forKey: Key.files) as? [String: String]
        var savedEnd = defaults.integer(forKey: Key.end)
        // A lock that was stopped while the clock was set forward picks up where it was
        if let files = saved, savedEnd > 0 {
            let check = FocusLockCore.clockShift(ClockAnchor(defaults.dictionary(forKey: Key.clock)),
                                                 wall: Date().timeIntervalSince1970,
                                                 mono: SystemClock.sinceBoot, boot: SystemClock.bootID)
            defaults.set(check.anchor.dictionary, forKey: Key.clock)
            if check.shift > 0 {
                saved = shifted(files, by: check.shift, shiftStart: true)
                savedEnd += check.shift
                defaults.set(saved, forKey: Key.files)
                defaults.set(savedEnd, forKey: Key.end)
                defaults.set(defaults.integer(forKey: Key.start) + check.shift, forKey: Key.start)
                flLog("session: clock was set \(check.shift)s forward while stopped; moved the end to match")
            }
        }

        let session: SessionGuard
        if let saved = saved, savedEnd > now {
            var files = saved
            if let diskEnd = epoch(disk[stateFile.path]), diskEnd > savedEnd {
                files[stateFile.path] = "\(diskEnd)\n"
            }
            let start = Date(timeIntervalSince1970: TimeInterval(defaults.integer(forKey: Key.start)))
            session = SessionGuard(files: files, start: start)
            flLog("session: resumed saved session ending \(session.end)")
        } else {
            guard (epoch(disk[stateFile.path]) ?? 0) > now else {
                // A lock that ran out while the Mac was off or the lock wasn't running: it counts
                if let saved = saved, savedEnd > 0 {
                    let start = Date(timeIntervalSince1970: TimeInterval(defaults.integer(forKey: Key.start)))
                    SessionRecorder.record(files: saved, start: start,
                                           end: Date(timeIntervalSince1970: TimeInterval(savedEnd)), outcome: .completed)
                }
                clearSaved()
                return nil
            }
            let start = ((try? FileManager.default.attributesOfItem(atPath: stateFile.path))?[.modificationDate] as? Date) ?? Date()
            session = SessionGuard(files: disk, start: start)
            defaults.removeObject(forKey: "sessionAttempts")   // a new session counts from zero
            defaults.set(ClockAnchor(wall: Date().timeIntervalSince1970, mono: SystemClock.sinceBoot,
                                     boot: SystemClock.bootID).dictionary, forKey: Key.clock)
        }
        session.save()
        session.enforce()
        CodeCustody.take(sessionHash: session.passcodeHash)
        return session
    }

    private func save() {
        let defaults = UserDefaults.standard
        defaults.set(files, forKey: Key.files)
        defaults.set(Int(end.timeIntervalSince1970), forKey: Key.end)
        defaults.set(Int(start.timeIntervalSince1970), forKey: Key.start)
        defaults.set(passcodeHash, forKey: Key.passcodeHash)
        defaults.synchronize()
    }

    static func clearSaved() {
        let defaults = UserDefaults.standard
        for k in [Key.files, Key.end, Key.start, Key.passcodeHash, Key.clock] { defaults.removeObject(forKey: k) }
        defaults.synchronize()
    }

    // MARK: Clock and extensions

    /// The session's files with the end (and with `shiftStart`, the Pomodoro start) moved later.
    private static func shifted(_ files: [String: String], by secs: Int, shiftStart: Bool) -> [String: String] {
        var out = files
        if let s = files[stateFile.path], let t = FocusLockCore.shiftEndFile(s, by: secs) { out[stateFile.path] = t }
        if shiftStart, let s = files[pomodoroFile.path], let t = FocusLockCore.shiftPomodoroFile(s, by: secs) {
            out[pomodoroFile.path] = t
        }
        if let s = files[netblockRequestFile.path] {
            out[netblockRequestFile.path] = FocusLockCore.shiftNetblockRequest(s, endBy: secs, startBy: shiftStart ? secs : 0)
        }
        return out
    }

    private func moveLater(by secs: Int, shiftStart: Bool) {
        files = Self.shifted(files, by: secs, shiftStart: shiftStart)
        if shiftStart { start = start.addingTimeInterval(TimeInterval(secs)) }
        save()
        enforce()
    }

    /// How far the clock has been set ahead of real time during this lock.
    var clockOffset: TimeInterval {
        ClockAnchor(UserDefaults.standard.dictionary(forKey: Key.clock))?.maxOffset ?? 0
    }

    /// Now, not counting time the clock was set forward during the lock (for emergency passes).
    var trustedNow: Date { Date().addingTimeInterval(-clockOffset) }

    /// Moves the whole session later by however far the clock was just set forward, so the lock
    /// still ends after the time it was meant to run. Returns the seconds moved.
    @discardableResult
    func checkClock() -> Int {
        let defaults = UserDefaults.standard
        let check = FocusLockCore.clockShift(ClockAnchor(defaults.dictionary(forKey: Key.clock)),
                                             wall: Date().timeIntervalSince1970,
                                             mono: SystemClock.sinceBoot, boot: SystemClock.bootID)
        if check.anchor != ClockAnchor(defaults.dictionary(forKey: Key.clock)) {
            defaults.set(check.anchor.dictionary, forKey: Key.clock)
        }
        guard check.shift > 0 else { return 0 }
        flLog("session: clock set \(check.shift)s forward; moved the session to match")
        moveLater(by: check.shift, shiftStart: true)
        return check.shift
    }

    /// Adds time to a timer or "until" lock (not a Pomodoro, whose end follows its rounds), up to
    /// 12 hours from now. Returns the seconds added, or nil.
    @discardableResult
    func extend(by secs: Int) -> Int? {
        guard pomodoro == nil,
              let added = FocusLockCore.extensionAllowed(end: end.timeIntervalSince1970,
                                                         now: Date().timeIntervalSince1970, wanted: secs)
        else { return nil }
        moveLater(by: added, shiftStart: false)
        flLog("session: extended by \(added)s, now ends \(end)")
        return added
    }

    var canExtend: Bool {
        pomodoro == nil && FocusLockCore.extensionAllowed(end: end.timeIntervalSince1970,
                                                          now: Date().timeIntervalSince1970, wanted: 60) != nil
    }

    /// Seconds asked for by a pending `focuslock extend`, if any. The request is consumed either way.
    func takeExtendRequest() -> Int? {
        let url = Self.extendRequestFile
        guard let s = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(at: url)
        return Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Puts back any guarded file that was deleted, changed or added since the session started.
    func enforce() {
        let fm = FileManager.default
        for url in Self.guardedFiles {
            let current = try? String(contentsOf: url, encoding: .utf8)
            let want = files[url.path]
            guard current != want else { continue }
            if let want = want {
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? want.write(to: url, atomically: true, encoding: .utf8)
                flLog("session: restored \(url.lastPathComponent)")
            } else {
                try? fm.removeItem(at: url)
                flLog("session: removed added \(url.lastPathComponent)")
            }
        }
        // passcode.txt put back (from a backup, say) mid-session goes back into custody
        if fm.fileExists(atPath: passcodeTextFile.path) { CodeCustody.take(sessionHash: passcodeHash) }
    }

    /// The code from a pending `focuslock unlock`, if any. The request is consumed either way.
    func takeUnlockRequest() -> String? {
        let url = Self.unlockRequestFile
        guard let s = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(at: url)
        // `focuslock pass` asks for an emergency pass instead of giving a code
        if s.trimmingCharacters(in: .whitespacesAndNewlines) == "pass" { return "pass" }
        return String(s.filter { $0.isASCII && $0.isNumber })
    }

    /// The session ended properly (time up or the right code): forget it and give the code back.
    func finish() {
        Self.clearSaved()
        try? FileManager.default.removeItem(at: Self.unlockRequestFile)
        try? FileManager.default.removeItem(at: Self.extendRequestFile)
        CodeCustody.restore()
    }

    /// Called when something other than this lock (launchctl bootout, kill) stops the process
    /// while the session is still due. Starts a detached helper that loads the lock's LaunchAgent
    /// again once this process is gone, unless the session was ended properly meanwhile (the CLI's
    /// unlock clears `sessionEnd` before it stops the lock).
    func scheduleRelaunch() {
        let script = """
        for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
          sleep 1
          end=$(defaults read com.focuslock.app \(Key.end) 2>/dev/null || echo 0)
          # Not compared with the clock, which may have been set forward; a lock that's
          # really over ends by itself once it's loaded
          [ "$end" -gt 0 ] 2>/dev/null || exit 0
          [ -f "$0" ] || exit 0
          if ! launchctl print "gui/$(id -u)/com.focuslock.agent" >/dev/null 2>&1; then
            launchctl bootstrap "gui/$(id -u)" "$0"
            exit 0
          fi
        done
        """
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // A new session, so launchd stopping this process's group doesn't stop the helper too
        posix_spawnattr_setflags(&attr, Int16(0x0400))   // POSIX_SPAWN_SETSID
        let plistPath: String = agentPlist.path
        let args: [String] = ["/bin/sh", "-c", script, plistPath]
        let argv: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, "/bin/sh", nil, &attr, argv, environ)
        flLog("session: stopped early, relaunch helper \(rc == 0 ? "started" : "failed (\(rc))")")
    }
}

/// A clock the user can't set: time since boot, counting sleep.
enum SystemClock {
    static var sinceBoot: Double {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let ticks = Double(mach_continuous_time())
        return ticks * Double(info.numer) / Double(info.denom) / 1_000_000_000
    }

    static let bootID: String = {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buf, &size, nil, 0) == 0 else { return "" }
        return String(cString: buf)
    }()
}

/// While a lock runs, the plain copy of the code (passcode.txt) is moved into the login keychain,
/// so it can't be read from Finder or Terminal during a break. It's put back when the lock ends,
/// or the next time the launcher opens.
enum CodeCustody {
    private static let base: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.focuslock.passcode",
        kSecAttrAccount as String: "passcode",
    ]

    private static func load() -> String? {
        var q = base
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func delete() { SecItemDelete(base as CFDictionary) }

    private static func readFile() -> String? {
        guard let raw = try? String(contentsOf: passcodeTextFile, encoding: .utf8) else { return nil }
        let digits = raw.filter { $0.isASCII && $0.isNumber }
        return digits.isEmpty ? nil : digits
    }

    /// Moves passcode.txt into the keychain if it holds this session's code. A file with some other
    /// code (one that can't end this lock) is left alone.
    static func take(sessionHash: String?) {
        guard let code = readFile(), let hash = sessionHash, sha256Hex(code) == hash else { return }
        delete()
        var add = base
        add[kSecValueData as String] = Data(code.utf8)
        add[kSecAttrLabel as String] = "FocusLock emergency code (held during a lock)"
        let status = SecItemAdd(add as CFDictionary, nil)
        // Only remove the file once the keychain copy reads back, so the code is never lost
        guard status == errSecSuccess, load() == code else {
            flLog("custody: keychain save failed (\(status)), leaving passcode.txt")
            return
        }
        try? FileManager.default.removeItem(at: passcodeTextFile)
        flLog("custody: code moved to the keychain")
    }

    /// Puts the code back in passcode.txt if it's still the current code, and empties the keychain.
    static func restore() {
        guard let code = load() else { return }
        let current = (try? String(contentsOf: hashFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if readFile() == nil, sha256Hex(code) == current {
            let old = umask(0o077)
            try? code.write(to: passcodeTextFile, atomically: true, encoding: .utf8)
            umask(old)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: passcodeTextFile.path)
        }
        if readFile() != nil || sha256Hex(code) != current { delete() }
    }

    /// For the launcher: is a lock's session still due (so the code stays hidden)?
    static var sessionActive: Bool {
        UserDefaults.standard.integer(forKey: "sessionEnd") > Int(Date().timeIntervalSince1970)
    }
}
