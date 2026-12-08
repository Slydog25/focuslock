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
    }

    private(set) var files: [String: String]
    let start: Date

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
        let saved = defaults.dictionary(forKey: Key.files) as? [String: String]
        let savedEnd = defaults.integer(forKey: Key.end)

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
                    defaults.set(true, forKey: "reflectPending")
                }
                clearSaved()
                return nil
            }
            let start = ((try? FileManager.default.attributesOfItem(atPath: stateFile.path))?[.modificationDate] as? Date) ?? Date()
            session = SessionGuard(files: disk, start: start)
            defaults.removeObject(forKey: "sessionAttempts")   // a new session counts from zero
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
        for k in [Key.files, Key.end, Key.start, Key.passcodeHash] { defaults.removeObject(forKey: k) }
        defaults.synchronize()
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
          [ "$end" -gt "$(date +%s)" ] 2>/dev/null || exit 0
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
