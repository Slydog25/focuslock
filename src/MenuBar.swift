// Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
// The menu bar item: during a lock, the time left and a way to add time; otherwise, starting the
// next lock in one click without opening the launcher window.
import Cocoa
import UserNotifications

/// A menu item that runs a closure. The handler is kept alive by the item.
@MainActor
private func menuItem(_ title: String, enabled: Bool = true, _ action: @escaping () -> Void) -> NSMenuItem {
    let handler = ButtonHandler(action: action)
    let item = NSMenuItem(title: title, action: #selector(ButtonHandler.fire), keyEquivalent: "")
    item.target = handler
    item.representedObject = handler
    item.isEnabled = enabled
    return item
}

@MainActor
private func infoItem(_ title: String) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    item.isEnabled = false
    return item
}

private let menuTimeFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "h:mm a"; return f }()

// MARK: - During a lock

/// Shown by the running lock. Visible during app and block locks and Pomodoro breaks (the full
/// lock hides the menu bar).
@MainActor
final class LockStatusItem: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private weak var app: AppDelegate?

    init(app: AppDelegate) {
        self.app = app
        super.init()
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "FocusLock")
            button.imagePosition = .imageLeading
            button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
    }

    /// "1h 05m", "42m", "30s": short enough for the menu bar, without a ticking seconds count.
    static func short(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s >= 3600 { return "\(s / 3600)h \(String(format: "%02d", (s % 3600) / 60))m" }
        if s >= 60 { return "\((s + 59) / 60)m" }
        return "\(s)s"
    }

    func refresh() {
        guard let s = app?.session, let button = item.button else { return }
        let now = Date()
        var title: String
        if let p = s.pomodoro {
            let phase = p.phase(at: now)
            let left = Int(min(phase.phaseEnd, s.end).timeIntervalSince(now).rounded(.up))
            title = (phase.isBreak ? "Break " : "") + Self.short(left)
        } else {
            title = Self.short(Int(s.end.timeIntervalSince(now).rounded(.up)))
        }
        if button.title != title { button.title = title }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let app = app, let s = app.session else { return }
        menu.addItem(infoItem("Ends at \(menuTimeFormat.string(from: s.end))"))
        if s.canExtend {
            menu.addItem(.separator())
            menu.addItem(menuItem("Add 15 Minutes") { [weak app] in app?.extendLock(by: 15 * 60) })
            menu.addItem(menuItem("Add 1 Hour") { [weak app] in app?.extendLock(by: 60 * 60) })
        }
        if app.inBreak || app.inLockIn {
            menu.addItem(.separator())
            menu.addItem(menuItem("Enter Code…") { [weak app] in app?.sessionPanel?.revealCodeEntry() })
        }
    }
}

extension AppDelegate {
    /// Adds time to the lock (timer and "until" locks). No code needed: more time is never a way out.
    func extendLock(by seconds: Int) {
        guard let s = session, s.extend(by: seconds) != nil else {
            NSSound.beep()
            return
        }
        tick()
    }
}

// MARK: - Between locks

/// Kept by the launcher when "Show in menu bar" is on: the launcher stays running in the menu bar
/// after its window is closed, and a login agent starts it there (without the window) at login.
@MainActor
final class LauncherMenuBar: NSObject, NSMenuDelegate {
    static let agentLabel = "com.focuslock.menubar"
    static let plist = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/com.focuslock.menubar.plist")
    private static let key = "showInMenuBar"

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    private let model: LauncherModel
    private let showWindow: () -> Void
    private var item: NSStatusItem?
    private var timer: Timer?

    init(model: LauncherModel, showWindow: @escaping () -> Void) {
        self.model = model
        self.showWindow = showWindow
        super.init()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sync() }
        }
        sync()
    }

    /// Shows or removes the item to match the setting, and hides it while a lock runs (the lock
    /// shows its own).
    func sync() {
        Self.syncLoginAgent()
        guard Self.enabled else {
            if let item = item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        if item == nil {
            let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            i.button?.image = NSImage(systemSymbolName: "lock", accessibilityDescription: "FocusLock")
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.delegate = self
            i.menu = menu
            item = i
        }
        item?.isVisible = !lockIsActive
    }

    /// The agent that opens FocusLock in the menu bar at login. Only written or removed here, never
    /// loaded now: loading it would start a second copy.
    static func syncLoginAgent() {
        let fm = FileManager.default
        guard enabled, let exe = Bundle.main.executablePath else {
            if fm.fileExists(atPath: plist.path) { try? fm.removeItem(at: plist) }
            return
        }
        let text = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>Label</key><string>\(agentLabel)</string>
          <key>ProgramArguments</key><array><string>\(Scheduler.xmlEscape(exe))</string><string>--menubar</string></array>
          <key>RunAtLoad</key><true/>
          <key>ProcessType</key><string>Interactive</string>
          <key>LimitLoadToSessionType</key><string>Aqua</string>
        </dict></plist>
        """
        if (try? String(contentsOf: plist, encoding: .utf8)) != text {
            try? fm.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? text.write(to: plist, atomically: true, encoding: .utf8)
        }
    }

    /// "1 hr", "25/5 × 4", "until 5:00 PM": the length the launcher would start.
    private var lengthText: String {
        switch model.kind {
        case .timer: return LauncherModel.span(model.timerMinutes)
        case .pomodoro: return "\(model.focusMinutes)/\(model.breakMinutes) × \(model.rounds)"
        case .until: return model.untilTarget.map { "until " + menuTimeFormat.string(from: $0) } ?? "until…"
        }
    }

    private var setupText: String {
        if let name = model.setupLabel { return name }
        switch model.setup.mode {
        case .screen: return "Whole screen"
        case .allow: return "Only these apps"
        case .block: return "Block distractions"
        }
    }

    private func start() {
        let status = model.startStatus
        guard status.ok else {
            NSApp.activate(ignoringOtherApps: true)
            LauncherModel.showError("Couldn't start the lock", status.text)
            return
        }
        model.start()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        model.refresh()
        let status = model.startStatus
        menu.addItem(menuItem("Start \(lengthText) · \(setupText)", enabled: status.ok) { [weak self] in self?.start() })
        if !status.ok { menu.addItem(infoItem(status.text)) }
        if !model.profiles.isEmpty {
            let sub = NSMenu()
            sub.autoenablesItems = false
            for p in model.profiles {
                sub.addItem(menuItem(p.name) { [weak self] in
                    self?.model.useProfile(p)
                    self?.start()
                })
            }
            let profiles = NSMenuItem(title: "Start With Profile", action: nil, keyEquivalent: "")
            profiles.submenu = sub
            menu.addItem(profiles)
        }
        if let next = ScheduleStore.next() {
            let f = DateFormatter()
            f.dateFormat = Calendar.current.isDateInToday(next.start) ? "h:mm a" : "EEE h:mm a"
            menu.addItem(.separator())
            menu.addItem(infoItem("Next scheduled: \(next.schedule.name), \(f.string(from: next.start))"))
        }
        menu.addItem(.separator())
        menu.addItem(menuItem("Open FocusLock") { [weak self] in self?.showWindow() })
        menu.addItem(menuItem("Quit FocusLock") { NSApp.terminate(nil) })
    }
}

// MARK: - Before a scheduled lock

/// A notification a few minutes before a scheduled lock starts, so there's time to save work.
/// Posted by the scheduler agent, which runs every 30 seconds while a schedule is on.
enum ScheduleNotice {
    static let lead: TimeInterval = 5 * 60
    private static let key = "scheduleWarned"

    static func check(now: Date = Date()) {
        guard let next = ScheduleStore.next(after: now) else { return }
        let left = next.start.timeIntervalSince(now)
        guard left > 0, left <= lead + 15 else { return }
        let id = "\(next.schedule.id)@\(Int(next.start.timeIntervalSince1970))"
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: key) != id else { return }
        defaults.set(id, forKey: key)
        let minutes = max(1, Int((left / 60).rounded(.up)))
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        post(id: id, title: "\(next.schedule.name) starts at \(f.string(from: next.start))",
             body: "FocusLock locks in \(minutes) minute\(minutes == 1 ? "" : "s"). Save your work.")
    }

    /// Waits (briefly) for the notification to be handed over, since the scheduler exits right after.
    private static func post(id: String, title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        let done = DispatchSemaphore(value: 0)
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
                flLog("scheduler: notifications are off, no heads-up for \(id)")
                done.signal()
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { error in
                if let error = error { flLog("scheduler: heads-up failed: \(error.localizedDescription)") }
                done.signal()
            }
        }
        _ = done.wait(timeout: .now() + 5)
    }

    /// Asks once for permission to show the heads-up (from the launcher, when a schedule is saved).
    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            flLog("notifications: \(granted ? "allowed" : "not allowed")")
        }
    }
}
