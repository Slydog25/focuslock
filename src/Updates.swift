// Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
// Checks GitHub for a newer FocusLock release. Only the launcher checks, never a running lock.
import Foundation

struct ReleaseInfo: Sendable {
    let version: String   // "1.1", without the tag's "v"
    let url: URL          // the release page, where the DMG is
}

enum UpdateChecker {
    static let latestURL = URL(string: "https://api.github.com/repos/Slydog25/focuslock/releases/latest")!
    static let releasesPage = URL(string: "https://github.com/Slydog25/focuslock/releases")!
    private static let autoKey = "checkForUpdates"
    private static let skippedKey = "skippedUpdateVersion"

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// On unless turned off from the FocusLock menu
    static var automatic: Bool {
        get { UserDefaults.standard.object(forKey: autoKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: autoKey) }
    }

    static var skippedVersion: String? {
        get { UserDefaults.standard.string(forKey: skippedKey) }
        set { UserDefaults.standard.set(newValue, forKey: skippedKey) }
    }

    enum Outcome: Sendable {
        case available(ReleaseInfo)
        case upToDate
        case failed(String)
    }

    /// Asks GitHub for the latest release. Calls back on the main queue.
    static func check(completion: @escaping @Sendable (Outcome) -> Void) {
        var req = URLRequest(url: latestURL, timeoutInterval: 15)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("FocusLock/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let current = currentVersion
        URLSession.shared.dataTask(with: req) { data, response, error in
            let outcome: Outcome
            if let error = error {
                outcome = .failed(error.localizedDescription)
            } else if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                outcome = .failed(http.statusCode == 404 ? "No releases found." : "GitHub returned \(http.statusCode).")
            } else if let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tag = json["tag_name"] as? String {
                let page = (json["html_url"] as? String).flatMap(URL.init(string:)) ?? releasesPage
                var version = tag
                if version.hasPrefix("v") || version.hasPrefix("V") { version.removeFirst() }
                outcome = FocusLockCore.isNewerVersion(tag, than: current)
                    ? .available(ReleaseInfo(version: version, url: page)) : .upToDate
            } else {
                outcome = .failed("Unexpected reply from GitHub.")
            }
            DispatchQueue.main.async {
                completion(outcome)
            }
        }.resume()
    }

    /// The automatic check each time the launcher opens: reports a newer release unless the user
    /// chose to skip that version. One small request, well within GitHub's limits.
    static func checkIfDue(completion: @escaping @Sendable (ReleaseInfo) -> Void) {
        guard automatic else { return }
        check { outcome in
            if case .available(let info) = outcome, info.version != UserDefaults.standard.string(forKey: skippedKey) {
                completion(info)
            }
        }
    }
}
