// FocusLock: lock your Mac's screen for a set time, with Spotify controls.
// Copyright (C) 2026 Slydog25
//
// This program is free software: you can redistribute it and/or modify it under
// the terms of the GNU General Public License as published by the Free Software
// Foundation, version 3.
//
// This program is distributed in the hope that it will be useful, but WITHOUT ANY
// WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A
// PARTICULAR PURPOSE. See the GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License along with
// this program. If not, see <https://www.gnu.org/licenses/>.
//
// SPDX-License-Identifier: GPL-3.0-only

import Cocoa
import SwiftUI
import ApplicationServices
import UniformTypeIdentifiers

// Launcher window for FocusLock (shown when the app is opened with no lock active). The window is
// SwiftUI (LauncherViews.swift); this file has the app delegate and the model behind it.

let passcodeTextFile = supportDir.appendingPathComponent("passcode.txt")

// MARK: - App delegate

@MainActor
final class LauncherController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private(set) static var shared: LauncherController?
    private var window: NSWindow!
    let model = LauncherModel()
    private var menuBar: LauncherMenuBar?
    private var startHidden = false

    static func run(hidden: Bool = false) {
        let controller = LauncherController()
        controller.startHidden = hidden
        shared = controller
        NSApp.delegate = controller
        NSApp.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(startHidden ? .accessory : .regular)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        if !startHidden && !ensureInstalled() { return }
        buildMenu()
        // A lock holds the code in the keychain while it runs; get it back if that lock is over
        if !CodeCustody.sessionActive { CodeCustody.restore() }
        model.load()
        menuBar = LauncherMenuBar(model: model) { [weak self] in self?.showWindow() }
        // First run: make an emergency code so there's always a way out
        if !FileManager.default.fileExists(atPath: hashFile.path) && model.savedCode == nil {
            if model.generateCode() { model.codeVisible = true; model.page = .settings; startHidden = false }
        }
        if startHidden { return }   // started at login: only the menu bar item until it's asked for
        showWindow()

        UpdateChecker.checkIfDue { info in
            Task { @MainActor in LauncherController.shared?.model.update = info }
        }
        if !UserDefaults.standard.bool(forKey: "hasSeenTutorial") {
            UserDefaults.standard.set(true, forKey: "hasSeenTutorial")
            TutorialController.shared.show()
        }
    }

    /// With the menu bar item on, closing the window leaves FocusLock in the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !LauncherMenuBar.enabled }

    func windowWillClose(_ notification: Notification) {
        guard LauncherMenuBar.enabled, (notification.object as? NSWindow) === window else { return }
        DispatchQueue.main.async { NSApp.setActivationPolicy(.accessory) }   // no Dock icon
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showWindow() }
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.refresh()
        // Brought forward by a lock that just ended, or opened again from Finder
        if window == nil || !window.isVisible { showWindow() }
    }

    /// Shows the launcher window, making it first if FocusLock started in the menu bar.
    func showWindow() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        if window == nil {
            buildWindow()
        } else {
            window.makeKeyAndOrderFront(nil)
        }
        model.refresh()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The Settings toggle.
    func setMenuBarEnabled(_ on: Bool) {
        LauncherMenuBar.enabled = on
        menuBar?.sync()
    }

    private func buildWindow() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 660),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "FocusLock"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 860, height: 600)
        w.delegate = self
        w.contentView = NSHostingView(rootView: LauncherRoot().environmentObject(model))
        w.setFrameAutosaveName("FocusLockLauncher")
        if !w.setFrameUsingName("FocusLockLauncher") { w.center() }
        w.makeKeyAndOrderFront(nil)
        model.window = w
        window = w
    }

    // MARK: Install location

    /// Locks run from a LaunchAgent that points at this app, so it can't run from the
    /// disk image or a quarantine (App Translocation) copy. Offer to move it.
    private func ensureInstalled() -> Bool {
        let path = Bundle.main.bundlePath
        guard path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/") else { return true }

        let alert = NSAlert()
        alert.messageText = "Move FocusLock to Applications"
        alert.informativeText = "FocusLock needs to be in your Applications folder to lock your screen."
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Quit")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else {
            NSApp.terminate(nil); return false
        }

        let dest = URL(fileURLWithPath: "/Applications/FocusLock.app")
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: dest.path) { try fm.trashItem(at: dest, resultingItemURL: nil) }
            try fm.copyItem(at: URL(fileURLWithPath: path), to: dest)
        } catch {
            LauncherModel.showError("Couldn't move FocusLock",
                                    "Drag FocusLock into your Applications folder yourself, then open it from there.\n\n\(error.localizedDescription)")
            NSApp.terminate(nil); return false
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: dest, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
        return false
    }

    // MARK: Menu

    private func buildMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu
        appMenu.addItem(withTitle: "About FocusLock",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates(_:)),
                        keyEquivalent: "").target = self
        let auto = appMenu.addItem(withTitle: "Check for Updates Automatically",
                                   action: #selector(toggleAutomaticUpdates(_:)), keyEquivalent: "")
        auto.target = self
        auto.state = UpdateChecker.automatic ? .on : .off
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide FocusLock", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit FocusLock", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenuItem.submenu = editMenu
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let viewMenuItem = NSMenuItem()
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: "View")
        viewMenuItem.submenu = viewMenu
        for (i, page) in LauncherPage.allCases.enumerated() {
            let item = viewMenu.addItem(withTitle: page.title, action: #selector(showPage(_:)), keyEquivalent: "\(i + 1)")
            item.tag = i
            item.target = self
        }

        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenuItem.submenu = windowMenu
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.windowsMenu = windowMenu

        let helpMenuItem = NSMenuItem()
        mainMenu.addItem(helpMenuItem)
        let helpMenu = NSMenu(title: "Help")
        helpMenuItem.submenu = helpMenu
        helpMenu.addItem(withTitle: "FocusLock Help", action: #selector(openTutorial(_:)), keyEquivalent: "?").target = self
        NSApp.helpMenu = helpMenu

        NSApp.mainMenu = mainMenu
    }

    @objc func showPage(_ sender: NSMenuItem) {
        model.page = LauncherPage.allCases[sender.tag]
    }

    @objc func openTutorial(_ sender: Any?) {
        TutorialController.shared.show()
    }

    @objc func toggleAutomaticUpdates(_ sender: NSMenuItem) {
        UpdateChecker.automatic.toggle()
        sender.state = UpdateChecker.automatic ? .on : .off
        model.objectWillChange.send()
    }

    @objc func checkForUpdates(_ sender: Any?) {
        model.checkForUpdates()
    }
}

// MARK: - Model

enum LauncherPage: String, CaseIterable, Identifiable {
    case focus, schedules, history, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .focus: return "Focus"
        case .schedules: return "Schedules"
        case .history: return "History"
        case .settings: return "Settings"
        }
    }
    var symbol: String {
        switch self {
        case .focus: return "scope"
        case .schedules: return "calendar"
        case .history: return "chart.bar.xaxis"
        case .settings: return "gearshape"
        }
    }
}

enum SessionKind: Int, CaseIterable, Identifiable {
    case timer, pomodoro, until
    var id: Int { rawValue }
    var title: String { ["Timer", "Pomodoro", "Until"][rawValue] }
}

struct PomodoroPreset {
    let name: String
    let focus: Int
    let breakMinutes: Int
    let rounds: Int
    let why: String
    let evidence: String
    var settings: String { "\(focus) min focus · \(breakMinutes) min break · \(rounds) rounds" }

    static let all: [PomodoroPreset] = [
        PomodoroPreset(name: "Classic", focus: 25, breakMinutes: 5, rounds: 4,
            why: "The standard Pomodoro. Fixed breaks like these lowered fatigue and kept motivation higher than taking breaks whenever you felt like it.",
            evidence: "Tested in a study of students (Biwer et al., 2023, 24/6 min)"),
        PomodoroPreset(name: "Short sprints", focus: 12, breakMinutes: 3, rounds: 6,
            why: "For days when it's hard to get started or your focus keeps slipping. Short fixed blocks did as well as the classic setup in the same study.",
            evidence: "Tested in the same study (Biwer et al., 2023, 12/3 min)"),
        PomodoroPreset(name: "Deep work", focus: 50, breakMinutes: 10, rounds: 3,
            why: "For writing, coding or problem sets where 25 minutes cuts you off mid-thought. Longer breaks were linked to bigger performance gains, and draining work may need 10+ minutes to recover.",
            evidence: "Indirect: review of 22 studies on short breaks (Albulescu et al., 2022)"),
        PomodoroPreset(name: "52/17", focus: 52, breakMinutes: 17, rounds: 3,
            why: "The average rhythm of the most productive users in one company's time-tracking data. Popular, but it's an observation, not an experiment.",
            evidence: "Weak: DeskTime user data, 2014, not peer reviewed"),
    ]
}

struct ResearchSource {
    let title: String
    let summary: String
    let url: String

    static let all: [ResearchSource] = [
        ResearchSource(title: "Biwer et al., 2023",
            summary: "Students studied with fixed breaks (24 min work / 6 min break, or 12 / 3) or took breaks whenever they wanted. Fixed breaks meant less fatigue and distraction and more concentration and motivation, and the same work got done in less time.",
            url: "https://pubmed.ncbi.nlm.nih.gov/36859717/"),
        ResearchSource(title: "Smits, Wenzel & de Bruin, 2025",
            summary: "Compared self-chosen, Pomodoro and Flowtime breaks. With Pomodoro breaks, fatigue rose and motivation fell faster than with self-chosen ones, but productivity and amount of work finished were the same.",
            url: "https://pmc.ncbi.nlm.nih.gov/articles/PMC12292963/"),
        ResearchSource(title: "Albulescu et al., 2022",
            summary: "Review of 22 studies (2,335 people) on breaks of 10 minutes or less. Breaks gave a small boost in energy and a small drop in fatigue. They didn't improve performance overall, only on less demanding tasks, and longer breaks were linked to bigger gains.",
            url: "https://pmc.ncbi.nlm.nih.gov/articles/PMC9432722/"),
        ResearchSource(title: "DeskTime, 2014",
            summary: "A time-tracking company found its most productive 10% of users averaged 52 minutes of work and 17 minutes of break. It's an average from their own data, not an experiment, and their 2021 repeat found 112 / 26.",
            url: "https://desktime.com/blog/52-17"),
    ]
}

@MainActor
final class LauncherModel: ObservableObject {
    weak var window: NSWindow?
    private let defaults = UserDefaults.standard

    @Published var page: LauncherPage = .focus { didSet { defaults.set(page.rawValue, forKey: "launcherPage") } }

    // Session length
    @Published var kind: SessionKind = .timer { didSet { defaults.set(kind.rawValue, forKey: "launcherMode") } }
    @Published var timerMinutes = 60 { didSet { defaults.set(timerMinutes, forKey: "timerMinutes") } }
    @Published var presetIndex = 0 { didSet { defaults.set(presetIndex, forKey: "pomodoroPreset"); applyPreset() } }
    @Published var focusMinutes = 25
    @Published var breakMinutes = 5
    @Published var rounds = 4
    @Published var untilDate = Date()
    @Published var now = Date()

    // What's locked
    @Published var setup = FocusProfile(id: "current", name: "Custom", mode: .screen) { didSet { saveSetup() } }
    @Published var setupProfileID: String?

    // Saved things
    @Published var profiles: [FocusProfile] = []
    @Published var schedules: [FocusSchedule] = []
    @Published var history: [HistoryEntry] = []
    @Published var passes = PassPolicy()
    @Published var netStatus: NetBlock.Status = .notInstalled
    @Published var accessibilityTrusted = AXIsProcessTrusted()

    // Code
    @Published var savedCode: String?
    @Published var codeVisible = false
    @Published var codeCopied = false
    @Published var textUnlockOn = false

    @Published var update: ReleaseInfo?
    @Published var busy = false

    private var clock: Timer?
    private var askedAccessibility = false

    func load() {
        if let p = defaults.string(forKey: "launcherPage").flatMap(LauncherPage.init(rawValue:)) { page = p }
        if let k = SessionKind(rawValue: defaults.integer(forKey: "launcherMode")) { kind = k }
        let t = defaults.integer(forKey: "timerMinutes")
        timerMinutes = t > 0 ? t : 60
        let p = defaults.integer(forKey: "pomodoroPreset")
        presetIndex = (0...PomodoroPreset.all.count).contains(p) ? p : 0
        if presetIndex == PomodoroPreset.all.count {
            focusMinutes = max(5, defaults.integer(forKey: "customFocus"))
            breakMinutes = max(1, defaults.integer(forKey: "customBreak"))
            rounds = max(1, defaults.integer(forKey: "customRounds"))
        }
        untilDate = Self.nextWholeHour()
        loadSetup()
        refresh()
        clock = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.now = Date() }
        }
    }

    /// Re-reads everything on disk (another window, the CLI or a finished lock may have changed it).
    func refresh() {
        now = Date()
        profiles = ProfileStore.load()
        schedules = ScheduleStore.load()
        history = HistoryStore.load()
        passes = PassStore.load()
        netStatus = NetBlock.status
        accessibilityTrusted = AXIsProcessTrusted()
        savedCode = Self.readSavedCode()
        textUnlockOn = FileManager.default.fileExists(atPath: textPhraseFile.path)
        if let id = setupProfileID, !profiles.contains(where: { $0.id == id }) { setupProfileID = nil }
    }

    // MARK: Setup (what the next lock covers)

    private func loadSetup() {
        if let data = defaults.data(forKey: "currentSetup"),
           let s = try? JSONDecoder().decode(FocusProfile.self, from: data) {
            setup = s
            setupProfileID = defaults.string(forKey: "currentSetupProfile")
            return
        }
        // Earlier versions: lockMode 0 whole screen, 1 apps and websites (2 was websites only)
        let mode = defaults.integer(forKey: "lockMode")
        var s = FocusProfile(id: "current", name: "Custom", mode: mode == 0 ? .screen : .allow)
        s.apps = defaults.stringArray(forKey: "lockApps") ?? []
        if let site = defaults.string(forKey: "lockSite") {
            s.sites = site.components(separatedBy: CharacterSet(charactersIn: ", \t\n\r"))
                .compactMap(FocusLockCore.normaliseSite)
        }
        if !s.sites.isEmpty, let b = defaults.string(forKey: "lockBrowser"), !s.apps.contains(b) { s.apps.append(b) }
        setup = s
    }

    private func saveSetup() {
        if let data = try? JSONEncoder().encode(setup) { defaults.set(data, forKey: "currentSetup") }
        // Still the chosen profile only while nothing differs from it
        if let id = setupProfileID, let p = profiles.first(where: { $0.id == id }), !Self.sameSetup(p, setup) {
            setupProfileID = nil
        }
        defaults.set(setupProfileID, forKey: "currentSetupProfile")
    }

    static func sameSetup(_ a: FocusProfile, _ b: FocusProfile) -> Bool {
        a.mode == b.mode && a.apps == b.apps && a.sites == b.sites && a.keywords == b.keywords
            && a.categories == b.categories && a.network == b.network
    }

    func useProfile(_ p: FocusProfile?) {
        if let p = p {
            setupProfileID = p.id
            var s = p
            s.id = "current"
            setup = s
        } else {
            setupProfileID = nil
            defaults.set(nil, forKey: "currentSetupProfile")
        }
    }

    /// Each mode keeps its own lists: the apps you stay in are not the apps you block.
    func setMode(_ m: FocusProfile.Mode) {
        guard m != setup.mode else { return }
        var byMode: [String: FocusProfile] = [:]
        if let data = defaults.data(forKey: "setupByMode"),
           let saved = try? JSONDecoder().decode([String: FocusProfile].self, from: data) { byMode = saved }
        byMode[setup.mode.rawValue] = setup
        if let data = try? JSONEncoder().encode(byMode) { defaults.set(data, forKey: "setupByMode") }
        var next = byMode[m.rawValue] ?? FocusProfile(id: "current", name: "Custom", mode: m)
        next.id = "current"
        next.mode = m
        setup = next
        if m != .screen { askAccessibilityIfNeeded() }
    }

    /// Lock-in and block modes take other apps out of full screen, which needs Accessibility.
    func askAccessibilityIfNeeded() {
        guard !AXIsProcessTrusted(), !askedAccessibility, let window = window else { return }
        askedAccessibility = true
        let alert = NSAlert()
        alert.messageText = "Block swiping to full-screen apps?"
        alert.informativeText = "During focus, FocusLock can take other apps out of full screen so you can't swipe over to them, and put them back when focus ends. This needs Accessibility access for FocusLock.\n\nWithout it, the lock still works, but full-screen apps can be peeked at with a swipe."
        alert.addButton(withTitle: "Allow…")
        alert.addButton(withTitle: "Not Now")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { Self.requestAccessibility() }
        }
    }

    static func requestAccessibility() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    func saveCurrentAsProfile(named name: String) {
        var p = setup
        p.name = name.trimmingCharacters(in: .whitespaces)
        p.id = profiles.first { $0.name.lowercased() == p.name.lowercased() }?.id ?? UUID().uuidString
        if let problem = p.problem { Self.showError("Couldn't save the profile", problem); return }
        var list = profiles
        list.removeAll { $0.id == p.id }
        list.append(p)
        if saveProfiles(list) { setupProfileID = p.id; saveSetup() }
    }

    @discardableResult
    func deleteProfile(_ p: FocusProfile) {
        if schedules.contains(where: { $0.profile == p.id }) {
            Self.showError("\(p.name) is used by a schedule", "Change or delete that schedule first.")
            return
        }
        if saveProfiles(profiles.filter { $0.id != p.id }), setupProfileID == p.id { useProfile(nil) }
    }

    func saveProfiles(_ list: [FocusProfile]) -> Bool {
        do { try ProfileStore.save(list) } catch {
            Self.showError("Couldn't save profiles", error.localizedDescription); return false
        }
        profiles = list
        return true
    }

    @discardableResult
    func saveSchedules(_ list: [FocusSchedule]) -> Bool {
        do { try ScheduleStore.save(list) } catch {
            Self.showError("Couldn't save schedules", error.localizedDescription); return false
        }
        schedules = list
        // For the heads-up a few minutes before a scheduled lock starts (macOS asks once)
        if list.contains(where: { $0.enabled }) { ScheduleNotice.requestPermission() }
        return true
    }

    // MARK: Length

    func applyPreset() {
        guard presetIndex < PomodoroPreset.all.count else { return }
        let p = PomodoroPreset.all[presetIndex]
        focusMinutes = p.focus
        breakMinutes = p.breakMinutes
        rounds = p.rounds
    }

    func saveCustomPomodoro() {
        defaults.set(focusMinutes, forKey: "customFocus")
        defaults.set(breakMinutes, forKey: "customBreak")
        defaults.set(rounds, forKey: "customRounds")
    }

    var pomodoroTotal: Int { rounds * focusMinutes + (rounds - 1) * breakMinutes }

    static func nextWholeHour() -> Date {
        let cal = Calendar.current
        let base = cal.date(from: cal.dateComponents([.year, .month, .day, .hour], from: Date())) ?? Date()
        return base.addingTimeInterval(3600)
    }

    /// The next time the until picker's clock time comes round.
    var untilTarget: Date? {
        let cal = Calendar.current
        let c = cal.dateComponents([.hour, .minute], from: untilDate)
        return cal.nextDate(after: now, matching: DateComponents(hour: c.hour, minute: c.minute), matchingPolicy: .nextTime)
    }

    func nudgeUntil(_ minutes: Int) {
        guard let current = untilTarget else { return }
        var target = current.addingTimeInterval(TimeInterval(minutes * 60))
        let minute = Calendar.current.component(.minute, from: target)
        target = target.addingTimeInterval(TimeInterval(-(minute % 5) * 60))
        let earliest = Date().addingTimeInterval(5 * 60)
        if target < earliest { target = earliest }
        if target > Date().addingTimeInterval(12 * 3600) { return }
        untilDate = target
    }

    static func span(_ minutes: Int) -> String {
        let h = minutes / 60, m = minutes % 60
        var parts: [String] = []
        if h > 0 { parts.append(h == 1 ? "1 hr" : "\(h) hrs") }
        if m > 0 || parts.isEmpty { parts.append("\(m) min") }
        return parts.joined(separator: " ")
    }

    static let timeFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "h:mm a"; return f }()

    // MARK: Start

    /// The line under the Start button, and whether Start can be pressed.
    var startStatus: (text: String, ok: Bool) {
        var length: String
        switch kind {
        case .timer:
            let end = now.addingTimeInterval(TimeInterval(timerMinutes * 60))
            length = "\(Self.span(timerMinutes)) · ends \(Self.timeFormat.string(from: end))"
            if timerMinutes < 1 || timerMinutes > 720 { return ("A lock can be 1 minute to 12 hours", false) }
        case .pomodoro:
            if pomodoroTotal > 720 { return ("Too long: 12 hours at most", false) }
            let end = now.addingTimeInterval(TimeInterval(pomodoroTotal * 60))
            length = "\(rounds) round\(rounds == 1 ? "" : "s") · \(Self.span(pomodoroTotal)) · ends \(Self.timeFormat.string(from: end))"
        case .until:
            guard let t = untilTarget else { return ("Pick a time", false) }
            let secs = Int(t.timeIntervalSince(now))
            if secs < 60 || secs > 12 * 3600 { return ("More than 12 hours away", false) }
            length = "Ends \(Self.timeFormat.string(from: t)) · in \(Self.span(max(1, secs / 60)))"
        }
        if let problem = setupProblem { return (problem, false) }
        return (length, true)
    }

    var setupProblem: String? {
        switch setup.mode {
        case .screen: return nil
        case .allow:
            if setup.apps.isEmpty { return "Add an app to stay in" }
            if !setup.sites.isEmpty && !setup.apps.contains(where: { SupportedBrowser.find($0) != nil }) {
                return "Add a browser (Safari, Chrome, Arc, Brave, Edge or Vivaldi) for the websites"
            }
            return nil
        case .block:
            if setup.apps.isEmpty && setup.allSites.isEmpty && setup.keywords.isEmpty {
                return "Choose something to block"
            }
            return nil
        }
    }

    var setupLabel: String? {
        setupProfileID.flatMap { id in profiles.first { $0.id == id }?.name }
    }

    func start() {
        let status = startStatus
        guard status.ok else { return }
        var args: [String]
        switch kind {
        case .timer: args = ["start", "\(timerMinutes * 60)s"]
        case .pomodoro:
            if presetIndex == PomodoroPreset.all.count { saveCustomPomodoro() }
            args = ["pomodoro", "\(focusMinutes)/\(breakMinutes)x\(rounds)"]
        case .until:
            guard let t = untilTarget else { return }
            args = ["start", "\(Int(t.timeIntervalSinceNow))s", "--kind", "until"]
        }
        args += setup.cliArguments
        if let label = setupLabel { args += ["--label", label] }
        runCLI(args) { ok, output in
            if ok { NSApp.terminate(nil) } else { Self.showError("Couldn't start the lock", output.isEmpty ? "The helper failed." : output) }
        }
    }

    /// Runs the bundled `focuslock` script.
    func runCLI(_ args: [String], completion: @escaping (Bool, String) -> Void) {
        guard let cli = Bundle.main.url(forResource: "focuslock", withExtension: nil) else {
            completion(false, "FocusLock is missing its helper; reinstall it.")
            return
        }
        busy = true
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = [cli.path] + args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do { try proc.run() } catch {
            busy = false
            completion(false, error.localizedDescription)
            return
        }
        proc.waitUntilExit()
        busy = false
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        completion(proc.terminationStatus == 0, out)
    }

    // MARK: History

    var summary: HistorySummary { FocusLockCore.summarize(history, now: now, calendar: .current) }

    // MARK: Passes and blocker

    func setPasses(_ n: Int) {
        do { passes = try PassStore.set(n) } catch { Self.showError("Couldn't change passes", error.localizedDescription) }
    }

    func installBlocker() {
        busy = true
        let err = NetBlock.install()
        busy = false
        netStatus = NetBlock.status
        if let e = err, e != "Cancelled" { Self.showError("Couldn't install the website blocker", e) }
    }

    func removeBlocker() {
        busy = true
        let err = NetBlock.uninstall()
        busy = false
        netStatus = NetBlock.status
        if let e = err, e != "Cancelled" { Self.showError("Couldn't remove the website blocker", e) }
    }

    // MARK: Code

    static func readSavedCode() -> String? {
        guard let raw = try? String(contentsOf: passcodeTextFile, encoding: .utf8) else { return nil }
        let digits = raw.filter { $0.isASCII && $0.isNumber }
        return digits.count == 40 ? digits : nil
    }

    /// "12345 67890 ..." in two lines of four blocks.
    static func formatCode(_ code: String) -> String {
        var blocks: [String] = []
        var idx = code.startIndex
        while idx < code.endIndex {
            let end = code.index(idx, offsetBy: 5, limitedBy: code.endIndex) ?? code.endIndex
            blocks.append(String(code[idx..<end]))
            idx = end
        }
        let first = blocks.prefix(4).joined(separator: "  ")
        let second = blocks.dropFirst(4).joined(separator: "  ")
        return second.isEmpty ? first : first + "\n" + second
    }

    func copyCode() {
        guard !CodeCustody.sessionActive, let code = savedCode else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        codeCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.codeCopied = false }
    }

    func confirmNewCode() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Make a new code?"
        alert.informativeText = "Your current code will stop working, for the lock screen and for texting. Give the new one to the person who holds your code."
        alert.addButton(withTitle: "New Code")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if generateCode() { codeVisible = true }
    }

    /// Makes a fresh 40-digit code and saves it (plain copy + passcode and text hashes).
    @discardableResult
    func generateCode() -> Bool {
        var code = ""
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<40 { code.append(String(Int.random(in: 0...9, using: &rng))) }
        ensureSupportDir()
        do {
            try code.write(to: passcodeTextFile, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: passcodeTextFile.path)
        } catch {
            Self.showError("Couldn't save the code", error.localizedDescription)
            return false
        }
        let hash = sha256Hex(code)
        try? hash.write(to: hashFile, atomically: true, encoding: .utf8)
        try? hash.write(to: textPhraseFile, atomically: true, encoding: .utf8)
        savedCode = code
        textUnlockOn = true
        return true
    }

    // MARK: Updates

    func checkForUpdates() {
        UpdateChecker.check { outcome in
            Task { @MainActor in
                let alert = NSAlert()
                switch outcome {
                case .available(let info):
                    alert.messageText = "FocusLock \(info.version) is available"
                    alert.informativeText = "You have \(UpdateChecker.currentVersion). Download the new version from GitHub, then drag it into Applications to replace this one."
                    alert.addButton(withTitle: "Download")
                    alert.addButton(withTitle: "Later")
                    if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(info.url) }
                    return
                case .upToDate:
                    alert.messageText = "FocusLock is up to date"
                    alert.informativeText = "You have the latest version, \(UpdateChecker.currentVersion)."
                case .failed(let reason):
                    alert.alertStyle = .warning
                    alert.messageText = "Couldn't check for updates"
                    alert.informativeText = reason
                }
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }
    }

    func skipUpdate() {
        if let v = update?.version { UpdateChecker.skippedVersion = v }
        update = nil
    }

    static func showError(_ message: String, _ detail: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: Apps

    struct AppChoice: Identifiable, Hashable {
        let id: String   // bundle id
        let name: String
    }

    /// Running apps (other than FocusLock), for the add-app menus.
    var runningApps: [AppChoice] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .map { AppChoice(id: $0.bundleIdentifier!, name: $0.localizedName ?? $0.bundleIdentifier!) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var installedBrowsers: [SupportedBrowser] {
        SupportedBrowser.all.filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundleID) != nil }
    }

    /// Lets the user pick an app from Finder. Returns its bundle id.
    func chooseApp() -> String? {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier,
              id != Bundle.main.bundleIdentifier else { return nil }
        return id
    }

    static func icon(for bundleID: String) -> NSImage {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSWorkspace.shared.icon(for: .application)
    }
}
