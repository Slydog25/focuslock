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
import ApplicationServices
import UniformTypeIdentifiers

// Launcher window for FocusLock (shown when the app is opened with no lock active).

let passcodeTextFile = supportDir.appendingPathComponent("passcode.txt")

@MainActor
final class LauncherController: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate {
    private static var shared: LauncherController?

    private var window: NSWindow!

    // Mode tabs
    private var modeTabs: NSSegmentedControl!
    private var timerPane: NSView!
    private var pomodoroPane: NSView!
    private var untilPane: NSView!

    // Code section
    private var codeLabel: NSTextField!
    private var codeCaption: NSTextField!
    private var codeShowButton: NSButton!
    private var copyButton: NSButton!
    private var newCodeButton: NSButton!
    private var copyResetWork: DispatchWorkItem?

    // Duration section
    private var durationSegments: NSSegmentedControl!
    private var selectedMinutes: Int = 60
    private var previousSegment: Int = 1
    private var customSheet: NSWindow?
    private var sheetHoursField: NSTextField!
    private var sheetHoursStepper: NSStepper!
    private var sheetMinutesField: NSTextField!
    private var sheetMinutesStepper: NSStepper!
    private var sheetCaption: NSTextField!
    private var sheetOKButton: NSButton!

    // Pomodoro section
    private var presetPopup: NSPopUpButton!
    private var customRow: NSView!
    private var pomodoroFocusField: NSTextField!
    private var pomodoroFocusStepper: NSStepper!
    private var pomodoroBreakField: NSTextField!
    private var pomodoroBreakStepper: NSStepper!
    private var pomodoroRoundsField: NSTextField!
    private var pomodoroRoundsStepper: NSStepper!
    private var suggestionsWindow: NSWindow?

    // Lock-in section
    private var lockModeRow: NSStackView!
    private var lockModePopup: NSPopUpButton!
    private var appsSection: NSStackView!
    private var appRowsStack: NSStackView!
    private var addAppButton: NSButton!
    private var websitesSection: NSStackView!
    private var siteRow: NSStackView!
    private var browserPopup: NSPopUpButton!
    private var siteField: NSTextField!
    private var siteHint: NSTextField!
    private var axAskedThisLaunch = false

    // Section headers that change with the mode
    private var durationHeader: NSTextField!
    private var codeDotsLabel: NSTextField!

    // Until section
    private var untilPicker: NSDatePicker!
    private var untilRelativeLabel: NSTextField!
    private var untilTimer: Timer?

    // Update banner (shown when GitHub has a newer release)
    private var mainStack: NSStackView!
    private var updateBanner: NSView?

    // Start
    private var startButton: NSButton!
    private var startCaption: NSTextField!

    static func run() {
        let controller = LauncherController()
        shared = controller
        NSApp.delegate = controller
        NSApp.run()
    }

    // MARK: - App lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        if !ensureInstalled() { return }
        buildMenu()
        buildWindow()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // A lock holds the code in the keychain while it runs; get it back if that lock is over
        if !CodeCustody.sessionActive { CodeCustody.restore() }
        // First run: make an emergency code so there's always a way out
        var generatedFirstCode = false
        if !FileManager.default.fileExists(atPath: hashFile.path) && readSavedCode() == nil {
            generatedFirstCode = generateAndSaveCode()
        }
        refreshCodeDisplay()
        if generatedFirstCode {
            setCodeVisible(true)
        }
        // Default duration: 1 hr
        selectedMinutes = 60
        previousSegment = 1
        durationSegments.selectedSegment = 1
        refreshStart()
        untilTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshStart()
            }
        }

        UpdateChecker.checkIfDue { info in
            Task { @MainActor in LauncherController.shared?.showUpdateBanner(info) }
        }

        // First launch: walk through the tutorial once
        if !UserDefaults.standard.bool(forKey: "hasSeenTutorial") {
            UserDefaults.standard.set(true, forKey: "hasSeenTutorial")
            TutorialController.shared.show()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    func windowWillClose(_ notification: Notification) {
        untilTimer?.invalidate()
        untilTimer = nil
    }

    // MARK: - Install location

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
            showError("Couldn't move FocusLock",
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

    // MARK: - Menu

    private func buildMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu
        appMenu.addItem(withTitle: "About FocusLock",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates(_:)),
                        keyEquivalent: "").target = self
        let auto = appMenu.addItem(withTitle: "Check for Updates Automatically",
                                   action: #selector(toggleAutomaticUpdates(_:)), keyEquivalent: "")
        auto.target = self
        auto.state = UpdateChecker.automatic ? .on : .off
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit FocusLock",
                        action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenuItem.submenu = editMenu
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let helpMenuItem = NSMenuItem()
        mainMenu.addItem(helpMenuItem)
        let helpMenu = NSMenu(title: "Help")
        helpMenuItem.submenu = helpMenu
        helpMenu.addItem(withTitle: "FocusLock Help", action: #selector(openTutorial(_:)), keyEquivalent: "?").target = self
        NSApp.helpMenu = helpMenu

        NSApp.mainMenu = mainMenu
    }

    @objc func openTutorial(_ sender: Any?) {
        TutorialController.shared.show()
    }

    // MARK: - Updates

    @objc func toggleAutomaticUpdates(_ sender: NSMenuItem) {
        UpdateChecker.automatic.toggle()
        sender.state = UpdateChecker.automatic ? .on : .off
    }

    @objc func checkForUpdates(_ sender: Any?) {
        UpdateChecker.check { outcome in
            Task { @MainActor in LauncherController.shared?.showUpdateResult(outcome) }
        }
    }

    private func showUpdateResult(_ outcome: UpdateChecker.Outcome) {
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

    private func showUpdateBanner(_ info: ReleaseInfo) {
        guard updateBanner == nil, let stack = mainStack else { return }
        let text = NSTextField(labelWithString: "FocusLock \(info.version) is available.")
        text.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let download = NSButton(title: "Download", target: nil, action: nil)
        download.bezelStyle = .rounded
        download.controlSize = .small
        let skip = NSButton(title: "Skip This Version", target: nil, action: nil)
        skip.bezelStyle = .rounded
        skip.controlSize = .small
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [text, spacer, skip, download])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        let banner = card(row)
        let downloadHandler = ButtonHandler(action: { NSWorkspace.shared.open(info.url) })
        download.target = downloadHandler
        download.action = #selector(ButtonHandler.fire)
        objc_setAssociatedObject(download, "handler", downloadHandler, .OBJC_ASSOCIATION_RETAIN)
        let skipHandler = ButtonHandler(action: { [weak self] in
            UpdateChecker.skippedVersion = info.version
            Task { @MainActor in self?.hideUpdateBanner() }
        })
        skip.target = skipHandler
        skip.action = #selector(ButtonHandler.fire)
        objc_setAssociatedObject(skip, "handler", skipHandler, .OBJC_ASSOCIATION_RETAIN)
        stack.insertArrangedSubview(banner, at: 0)
        fullWidth(banner, in: stack)
        updateBanner = banner
        resizeWindowToFit()
    }

    private func hideUpdateBanner() {
        updateBanner?.removeFromSuperview()
        updateBanner = nil
        resizeWindowToFit()
    }

    // MARK: - Window

    private func buildWindow() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 100),
                         styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        w.title = "FocusLock"
        w.isReleasedWhenClosed = false
        w.delegate = self
        window = w

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        mainStack = stack

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20)
        ])
        w.contentView = content

        // 1. Mode tabs
        let tabs = NSSegmentedControl(labels: ["Timer", "Pomodoro", "Until"],
                                      trackingMode: .selectOne,
                                      target: self,
                                      action: #selector(modeChanged))
        if #available(macOS 11.0, *) {
            tabs.controlSize = .large
        } else {
            tabs.controlSize = .regular
        }
        if #available(macOS 10.13, *) {
            tabs.segmentDistribution = .fillEqually
        }
        let savedMode = UserDefaults.standard.integer(forKey: "launcherMode")
        tabs.selectedSegment = (savedMode >= 0 && savedMode <= 2) ? savedMode : 0
        modeTabs = tabs
        stack.addArrangedSubview(tabs)
        fullWidth(tabs, in: stack)

        // 2. Duration section
        durationHeader = sectionHeader("How long")
        stack.addArrangedSubview(durationHeader)
        stack.setCustomSpacing(6, after: durationHeader)

        let panesStack = NSStackView()
        panesStack.orientation = .vertical
        panesStack.alignment = .leading
        panesStack.spacing = 10

        timerPane = buildTimerPane()
        panesStack.addArrangedSubview(timerPane)

        pomodoroPane = buildPomodoroPane()
        panesStack.addArrangedSubview(pomodoroPane)

        untilPane = buildUntilPane()
        panesStack.addArrangedSubview(untilPane)

        let durationCard = card(panesStack)
        stack.addArrangedSubview(durationCard)
        fullWidth(durationCard, in: stack)

        // 3. Stay in section
        let stayHeader = sectionHeader("Focus")
        stack.addArrangedSubview(stayHeader)
        stack.setCustomSpacing(6, after: stayHeader)

        let stayInner = NSStackView()
        stayInner.orientation = .vertical
        stayInner.alignment = .leading
        stayInner.spacing = 10

        lockModeRow = NSStackView()
        lockModeRow.orientation = .horizontal
        lockModeRow.alignment = .centerY
        lockModeRow.spacing = 8
        lockModeRow.addArrangedSubview(label("Stay in"))
        let lockSpacer = NSView()
        lockSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        lockModeRow.addArrangedSubview(lockSpacer)
        lockModePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        lockModePopup.addItems(withTitles: ["Whole screen", "Chosen apps and websites"])
        lockModePopup.target = self
        lockModePopup.action = #selector(lockModeChanged)
        lockModeRow.addArrangedSubview(lockModePopup)
        stayInner.addArrangedSubview(lockModeRow)
        fullWidth(lockModeRow, in: stayInner)

        // Apps section (mode 1)
        appsSection = NSStackView()
        appsSection.orientation = .vertical
        appsSection.alignment = .leading
        appsSection.spacing = 10

        let appsSeparator = separator()
        appsSection.addArrangedSubview(appsSeparator)
        fullWidth(appsSeparator, in: appsSection)

        let appsSubheader = NSTextField(labelWithString: "Apps")
        appsSubheader.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        appsSubheader.textColor = .secondaryLabelColor
        appsSection.addArrangedSubview(appsSubheader)

        appRowsStack = NSStackView()
        appRowsStack.orientation = .vertical
        appRowsStack.alignment = .leading
        appRowsStack.spacing = 6
        appsSection.addArrangedSubview(appRowsStack)
        fullWidth(appRowsStack, in: appsSection)

        addAppButton = NSButton(title: "Add app", target: self, action: #selector(addAppRowFromButton))
        addAppButton.isBordered = false
        addAppButton.image = NSImage(systemSymbolName: "plus.circle.fill", accessibilityDescription: nil)
        addAppButton.imagePosition = .imageLeading
        addAppButton.contentTintColor = .controlAccentColor
        appsSection.addArrangedSubview(addAppButton)
        stayInner.addArrangedSubview(appsSection)
        fullWidth(appsSection, in: stayInner)

        // Websites section (mode 1)
        websitesSection = NSStackView()
        websitesSection.orientation = .vertical
        websitesSection.alignment = .leading
        websitesSection.spacing = 10

        let sitesSeparator = separator()
        websitesSection.addArrangedSubview(sitesSeparator)
        fullWidth(sitesSeparator, in: websitesSection)

        let sitesSubheader = NSTextField(labelWithString: "Websites")
        sitesSubheader.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        sitesSubheader.textColor = .secondaryLabelColor
        websitesSection.addArrangedSubview(sitesSubheader)

        siteRow = NSStackView()
        siteRow.orientation = .horizontal
        siteRow.alignment = .centerY
        siteRow.spacing = 8
        browserPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        browserPopup.target = self
        browserPopup.action = #selector(browserChanged)
        siteRow.addArrangedSubview(browserPopup)
        siteField = NSTextField()
        siteField.placeholderString = "desmos.com, docs.google.com"
        siteField.delegate = self
        siteField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        siteField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        siteRow.addArrangedSubview(siteField)
        websitesSection.addArrangedSubview(siteRow)
        fullWidth(siteRow, in: websitesSection)

        siteHint = wrappingCaption("Leave empty if you don't need a browser. With websites listed, tabs on other sites switch back to an allowed one. Subdomains count: google.com allows all of Google.")
        websitesSection.addArrangedSubview(siteHint)
        fullWidth(siteHint, in: websitesSection)

        stayInner.addArrangedSubview(websitesSection)
        fullWidth(websitesSection, in: stayInner)

        let stayCard = card(stayInner)
        stack.addArrangedSubview(stayCard)
        fullWidth(stayCard, in: stack)

        // Populate lock-in popups and restore saved choices
        populateBrowserPopup()
        restoreLockInDefaults()
        refreshLockInRows()

        // 4. Start button
        startButton = NSButton(title: "Start", target: self, action: #selector(start))
        startButton.bezelStyle = .rounded
        if #available(macOS 11.0, *) {
            startButton.controlSize = .large
            startButton.bezelColor = .controlAccentColor
        } else {
            startButton.controlSize = .regular
        }
        startButton.keyEquivalent = "\r"
        stack.addArrangedSubview(startButton)
        fullWidth(startButton, in: stack)

        // 5. Start caption
        startCaption = wrappingCaption("")
        startCaption.alignment = .center
        stack.addArrangedSubview(startCaption)
        fullWidth(startCaption, in: stack)

        // 6. Emergency code section
        let codeHeader = sectionHeader("Emergency code")
        stack.addArrangedSubview(codeHeader)
        stack.setCustomSpacing(6, after: codeHeader)

        let codeInner = NSStackView()
        codeInner.orientation = .vertical
        codeInner.alignment = .leading
        codeInner.spacing = 10

        let codeRow = NSStackView()
        codeRow.orientation = .horizontal
        codeRow.alignment = .centerY
        codeRow.spacing = 8

        codeLabel = NSTextField(labelWithString: "")
        codeLabel.font = NSFont.monospacedSystemFont(ofSize: 17, weight: .medium)
        codeLabel.isSelectable = true
        codeLabel.lineBreakMode = .byClipping
        codeLabel.maximumNumberOfLines = 2
        codeLabel.isHidden = true
        codeRow.addArrangedSubview(codeLabel)

        codeDotsLabel = NSTextField(labelWithString: "••••  ••••")
        codeDotsLabel.font = NSFont.monospacedSystemFont(ofSize: 17, weight: .medium)
        codeDotsLabel.textColor = .secondaryLabelColor
        codeRow.addArrangedSubview(codeDotsLabel)

        let codeSpacer = NSView()
        codeSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        codeRow.addArrangedSubview(codeSpacer)

        codeShowButton = NSButton(title: "Show", target: self, action: #selector(toggleCodeVisibility))
        codeShowButton.bezelStyle = .rounded
        codeShowButton.controlSize = .small
        codeRow.addArrangedSubview(codeShowButton)

        copyButton = makeButton(title: "Copy", symbol: "doc.on.doc",
                                action: #selector(copyCode))
        copyButton.controlSize = .small
        codeRow.addArrangedSubview(copyButton)

        newCodeButton = makeButton(title: "New code", symbol: "arrow.clockwise",
                                   action: #selector(newCode))
        newCodeButton.controlSize = .small
        codeRow.addArrangedSubview(newCodeButton)

        codeInner.addArrangedSubview(codeRow)
        fullWidth(codeRow, in: codeInner)

        codeCaption = wrappingCaption("Give this to someone you trust. If they text it to you, the lock ends.")
        codeInner.addArrangedSubview(codeCaption)
        fullWidth(codeCaption, in: codeInner)

        let codeCard = card(codeInner)
        stack.addArrangedSubview(codeCard)
        fullWidth(codeCard, in: stack)

        // 7. Footer
        let footer = NSTextField(labelWithString: "")
        textUnlockLabel = footer
        footer.font = NSFont.systemFont(ofSize: 11)
        footer.textColor = .tertiaryLabelColor
        let helpButton = NSButton(title: "", target: self, action: #selector(openTutorial(_:)))
        helpButton.bezelStyle = .helpButton
        helpButton.toolTip = "FocusLock Help"
        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let footerRow = NSStackView(views: [footer, footerSpacer, helpButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        stack.addArrangedSubview(footerRow)
        fullWidth(footerRow, in: stack)

        // Apply initial mode visibility
        applyModeVisibility()
        refreshStart()

        // Size the window to fit the content
        content.layoutSubtreeIfNeeded()
        let fitting = content.fittingSize
        w.setContentSize(NSSize(width: 480, height: fitting.height))
    }

    private func buildTimerPane() -> NSView {
        let pane = NSStackView()
        pane.orientation = .vertical
        pane.alignment = .leading
        pane.spacing = 8

        let segments = NSSegmentedControl(labels: ["30 min", "1 hr", "2 hrs", "Custom…"],
                                          trackingMode: .selectOne,
                                          target: self,
                                          action: #selector(durationSegmentChanged))
        if #available(macOS 11.0, *) {
            segments.controlSize = .large
        } else {
            segments.controlSize = .regular
        }
        segments.selectedSegment = 1
        durationSegments = segments
        pane.addArrangedSubview(segments)
        return pane
    }

    private func buildPomodoroPane() -> NSView {
        let pane = NSStackView()
        pane.orientation = .vertical
        pane.alignment = .leading
        pane.spacing = 8

        let presetRow = NSStackView()
        presetRow.orientation = .horizontal
        presetRow.alignment = .centerY
        presetRow.spacing = 8

        presetPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        presetPopup.addItems(withTitles: ["Classic · 25/5 × 4",
                                          "Short sprints · 12/3 × 6",
                                          "Deep work · 50/10 × 3",
                                          "52/17 · 52/17 × 3",
                                          "Custom"])
        presetPopup.target = self
        presetPopup.action = #selector(presetChanged)
        presetRow.addArrangedSubview(presetPopup)

        let whyButton = NSButton(title: "Why?", target: self, action: #selector(showSuggestions))
        whyButton.isBordered = false
        whyButton.contentTintColor = .linkColor
        presetRow.addArrangedSubview(whyButton)
        pane.addArrangedSubview(presetRow)

        pomodoroFocusField = makeNumberField(max: 120)
        pomodoroFocusStepper = makeStepper(min: 5, max: 120, increment: 5, wraps: false)
        pomodoroFocusStepper.target = self
        pomodoroFocusStepper.action = #selector(pomodoroFocusStepperChanged)

        pomodoroBreakField = makeNumberField(max: 30)
        pomodoroBreakStepper = makeStepper(min: 1, max: 30, increment: 1, wraps: false)
        pomodoroBreakStepper.target = self
        pomodoroBreakStepper.action = #selector(pomodoroBreakStepperChanged)

        pomodoroRoundsField = makeNumberField(max: 12)
        pomodoroRoundsStepper = makeStepper(min: 1, max: 12, increment: 1, wraps: false)
        pomodoroRoundsStepper.target = self
        pomodoroRoundsStepper.action = #selector(pomodoroRoundsStepperChanged)

        let focusLabel = label("Focus")
        focusLabel.alignment = .right
        let breakLabel = label("Break")
        breakLabel.alignment = .right
        let roundsLabel = label("Rounds")
        roundsLabel.alignment = .right

        let grid = NSGridView(views: [
            [focusLabel, pomodoroFocusField, pomodoroFocusStepper, label("min")],
            [breakLabel, pomodoroBreakField, pomodoroBreakStepper, label("min")],
            [roundsLabel, pomodoroRoundsField, pomodoroRoundsStepper, NSView()]
        ])
        grid.rowSpacing = 6
        grid.columnSpacing = 6
        grid.column(at: 0).xPlacement = .trailing
        customRow = grid

        pane.addArrangedSubview(customRow)

        // Defaults: 25 / 5 / 4
        pomodoroFocusField.integerValue = 25
        pomodoroFocusStepper.integerValue = 25
        pomodoroBreakField.integerValue = 5
        pomodoroBreakStepper.integerValue = 5
        pomodoroRoundsField.integerValue = 4
        pomodoroRoundsStepper.integerValue = 4

        // Restore saved preset
        let savedPreset = UserDefaults.standard.integer(forKey: "pomodoroPreset")
        let presetIndex = (savedPreset >= 0 && savedPreset < presetPopup.numberOfItems) ? savedPreset : 0
        presetPopup.selectItem(at: presetIndex)
        applyPreset(at: presetIndex, writeFields: true)
        customRow.isHidden = presetIndex != 4

        return pane
    }

    private func buildUntilPane() -> NSView {
        let pane = NSStackView()
        pane.orientation = .vertical
        pane.alignment = .leading
        pane.spacing = 8

        // A large, borderless clock: click the hour or minutes and type, or use the arrow keys
        untilPicker = NSDatePicker()
        untilPicker.datePickerStyle = .textField
        untilPicker.datePickerElements = .hourMinute
        untilPicker.isBezeled = false
        untilPicker.isBordered = false
        untilPicker.drawsBackground = false
        untilPicker.font = NSFont.monospacedDigitSystemFont(ofSize: 30, weight: .medium)
        untilPicker.dateValue = nextWholeHour()
        untilPicker.target = self
        untilPicker.action = #selector(untilPickerChanged)

        untilRelativeLabel = NSTextField(labelWithString: "")
        untilRelativeLabel.font = NSFont.systemFont(ofSize: 13)
        untilRelativeLabel.textColor = .secondaryLabelColor

        let timeRow = NSStackView(views: [untilPicker, untilRelativeLabel])
        timeRow.orientation = .horizontal
        timeRow.alignment = .firstBaseline
        timeRow.spacing = 10
        pane.addArrangedSubview(timeRow)

        let nudges = NSStackView()
        nudges.orientation = .horizontal
        nudges.spacing = 6
        for (title, minutes) in [("−15 min", -15), ("+15 min", 15), ("+1 hr", 60)] {
            let b = NSButton(title: title, target: self, action: #selector(nudgeUntil(_:)))
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.tag = minutes
            nudges.addArrangedSubview(b)
        }
        pane.addArrangedSubview(nudges)
        updateUntilRelative()
        return pane
    }

    /// Resize the window to fit its content, keeping the top edge in place.
    private func resizeWindowToFit() {
        guard let w = window, let content = w.contentView else { return }
        let top = w.frame.maxY
        content.layoutSubtreeIfNeeded()
        let fitting = content.fittingSize
        w.setContentSize(NSSize(width: 480, height: fitting.height))
        if w.isVisible { w.setFrameTopLeftPoint(NSPoint(x: w.frame.minX, y: top)) }
    }

    // MARK: - Helpers

    private func sectionTitle(_ text: String) -> NSTextField {
        return sectionHeader(text)
    }

    private func sectionHeader(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        l.textColor = .secondaryLabelColor
        return l
    }

    private func caption(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: 11)
        l.textColor = .secondaryLabelColor
        return l
    }

    private func wrappingCaption(_ text: String) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = NSFont.systemFont(ofSize: 11)
        l.textColor = .secondaryLabelColor
        l.preferredMaxLayoutWidth = 400
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return l
    }

    private func card(_ content: NSView) -> NSView {
        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = 10
        box.borderWidth = 0.5
        box.borderColor = NSColor.separatorColor
        box.fillColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(white: 1, alpha: 0.05)
                : NSColor(white: 0, alpha: 0.035)
        }
        box.contentViewMargins = .zero
        box.titlePosition = .noTitle
        box.translatesAutoresizingMaskIntoConstraints = false

        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14),
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: 12),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -12)
        ])
        return box
    }

    private func fullWidth(_ view: NSView, in stack: NSStackView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        return box
    }

    private func label(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: 13)
        return l
    }

    private func makeButton(title: String, symbol: String, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.imagePosition = .imageLeading
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return b
    }

    private func makeNumberField(max: Int) -> NSTextField {
        let f = NSTextField()
        f.alignment = .right
        f.delegate = self
        f.translatesAutoresizingMaskIntoConstraints = false
        f.widthAnchor.constraint(equalToConstant: 44).isActive = true
        let formatter = NumberFormatter()
        formatter.numberStyle = .none
        formatter.minimum = 0
        formatter.maximum = NSNumber(value: max)
        formatter.allowsFloats = false
        f.formatter = formatter
        return f
    }

    private func makeStepper(min: Int, max: Int, increment: Int, wraps: Bool) -> NSStepper {
        let s = NSStepper()
        s.minValue = Double(min)
        s.maxValue = Double(max)
        s.increment = Double(increment)
        s.valueWraps = wraps
        s.autorepeat = true
        return s
    }

    // MARK: - Mode tabs

    private var currentMode: Int { modeTabs.selectedSegment }

    @objc private func modeChanged() {
        UserDefaults.standard.set(currentMode, forKey: "launcherMode")
        applyModeVisibility()
        refreshStart()
        resizeWindowToFit()
    }

    private func applyModeVisibility() {
        let mode = currentMode
        timerPane.isHidden = mode != 0
        pomodoroPane.isHidden = mode != 1
        untilPane.isHidden = mode != 2
        switch mode {
        case 0: durationHeader?.stringValue = "How long"
        case 1: durationHeader?.stringValue = "Rounds"
        case 2: durationHeader?.stringValue = "Lock until"
        default: break
        }
    }

    // MARK: - Lock-in options

    private var lockMode: Int { lockModePopup.indexOfSelectedItem }

    private func icon16(_ image: NSImage) -> NSImage {
        let copy = image.copy() as! NSImage
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }

    private func populateAppPopup(_ popup: NSPopUpButton) {
        popup.removeAllItems()
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular
                && $0.bundleIdentifier != nil
                && $0.bundleIdentifier != Bundle.main.bundleIdentifier
        }
        let sorted = running.sorted {
            ($0.localizedName ?? "").localizedCaseInsensitiveCompare($1.localizedName ?? "") == .orderedAscending
        }
        for app in sorted {
            guard let bundleID = app.bundleIdentifier else { continue }
            let item = NSMenuItem(title: app.localizedName ?? bundleID, action: nil, keyEquivalent: "")
            item.representedObject = bundleID
            if let icon = app.icon { item.image = icon16(icon) }
            popup.menu?.addItem(item)
        }
        popup.menu?.addItem(.separator())
        let other = NSMenuItem(title: "Other…", action: nil, keyEquivalent: "")
        popup.menu?.addItem(other)
    }

    private func populateBrowserPopup() {
        browserPopup.removeAllItems()
        var anyInstalled = false
        for browser in SupportedBrowser.all {
            guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser.bundleID) != nil else { continue }
            anyInstalled = true
            let item = NSMenuItem(title: browser.name, action: nil, keyEquivalent: "")
            item.representedObject = browser.bundleID
            let icon = NSWorkspace.shared.icon(forFile: NSWorkspace.shared
                .urlForApplication(withBundleIdentifier: browser.bundleID)!.path)
            item.image = icon16(icon)
            browserPopup.menu?.addItem(item)
        }
        if !anyInstalled {
            siteField.isEnabled = false
            browserPopup.isEnabled = false
        }
    }

    private func restoreLockInDefaults() {
        let defaults = UserDefaults.standard
        let mode = defaults.integer(forKey: "lockMode")
        if mode == 2 {
            lockModePopup.selectItem(at: 1)
        } else if mode == 0 || mode == 1 {
            lockModePopup.selectItem(at: mode)
        } else {
            lockModePopup.selectItem(at: 0)
        }

        // Apps: prefer the new list, fall back to the old single value.
        var savedApps = defaults.stringArray(forKey: "lockApps") ?? []
        let neverSaved = defaults.object(forKey: "lockApps") == nil
        if neverSaved {
            // First run since apps and websites were merged into one mode: keep only what the old
            // mode used, so an old "One app" choice doesn't suddenly allow an old website too
            if mode == 2 {
                defaults.set([String](), forKey: "lockApps")
            } else {
                if let oldApp = defaults.string(forKey: "lockApp") { savedApps = [oldApp] }
                defaults.removeObject(forKey: "lockSite")
            }
        }
        // Skip apps that have since been removed, so a row doesn't quietly pick some other app.
        // No rows is fine (websites only); a brand-new setup starts with one row.
        let available = savedApps.filter {
            !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
                || NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
        }
        for appID in available {
            addAppRow(selecting: appID)
        }
        if available.isEmpty && neverSaved && mode != 2 {
            addAppRowFromButton()
        }

        if let browserID = defaults.string(forKey: "lockBrowser") {
            for item in browserPopup.itemArray {
                if (item.representedObject as? String) == browserID {
                    browserPopup.select(item)
                    break
                }
            }
        }
        if let site = defaults.string(forKey: "lockSite") {
            siteField.stringValue = site
        }
    }

    private func selectAppItem(_ popup: NSPopUpButton, bundleID: String) -> Bool {
        for item in popup.itemArray {
            if (item.representedObject as? String) == bundleID {
                popup.select(item)
                return true
            }
        }
        return false
    }

    private func insertAppItem(_ popup: NSPopUpButton, bundleID: String, name: String, icon: NSImage?) {
        let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
        item.representedObject = bundleID
        if let icon = icon { item.image = icon16(icon) }
        // Insert above the separator (which is the second-to-last item)
        let count = popup.numberOfItems
        let insertIndex = max(0, count - 2)
        popup.menu?.insertItem(item, at: insertIndex)
    }

    private func refreshLockInRows() {
        let mode = lockMode
        appsSection.isHidden = mode != 1
        addAppButton.isEnabled = appRowsStack.arrangedSubviews.count < 8
        websitesSection.isHidden = mode != 1
        siteRow.isHidden = mode != 1
        siteHint.isHidden = mode != 1
        resizeWindowToFit()
    }

    @objc private func lockModeChanged() {
        UserDefaults.standard.set(lockMode, forKey: "lockMode")
        refreshLockInRows()
        refreshStart()

        if lockMode != 0 && !AXIsProcessTrusted() && !axAskedThisLaunch {
            axAskedThisLaunch = true
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "Block swiping to full-screen apps?"
            alert.informativeText = "During focus, FocusLock can take other apps out of full screen so you can't swipe over to them, and put them back when focus ends. This needs Accessibility access for FocusLock.\n\nWithout it, lock-in still works, but full-screen apps can be peeked at with a swipe."
            alert.addButton(withTitle: "Allow…")
            alert.addButton(withTitle: "Not Now")
            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn {
                    _ = AXIsProcessTrustedWithOptions(
                        [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
                }
            }
        }
    }

    @objc private func appChanged(_ sender: NSPopUpButton) {
        let item = sender.selectedItem
        if item?.title == "Other…" {
            chooseOtherApp(sender)
            return
        }
        saveLockApps()
        refreshStart()
    }

    private func chooseOtherApp(_ popup: NSPopUpButton) {
        let previous = popup.selectedItem
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            guard let self = self else { return }
            if response == .OK, let url = panel.url {
                let name = FileManager.default.displayName(atPath: url.path)
                    .replacingOccurrences(of: ".app", with: "")
                let bundleID = Bundle(url: url)?.bundleIdentifier ?? ""
                if !bundleID.isEmpty {
                    if !self.selectAppItem(popup, bundleID: bundleID) {
                        self.insertAppItem(popup, bundleID: bundleID, name: name,
                                           icon: NSWorkspace.shared.icon(forFile: url.path))
                        _ = self.selectAppItem(popup, bundleID: bundleID)
                    }
                    self.saveLockApps()
                }
                self.refreshStart()
            } else {
                // Cancel: reselect the previously selected app
                if let prev = previous {
                    popup.select(prev)
                }
            }
        }
    }

    @objc private func browserChanged() {
        if let bundleID = browserPopup.selectedItem?.representedObject as? String {
            UserDefaults.standard.set(bundleID, forKey: "lockBrowser")
        }
        refreshStart()
    }

    private var selectedBrowserBundleID: String? {
        browserPopup.selectedItem?.representedObject as? String
    }

    // MARK: - App rows

    private var appPopups: [NSPopUpButton] {
        appRowsStack.arrangedSubviews.compactMap { ($0 as? NSStackView)?.arrangedSubviews.first as? NSPopUpButton }
    }

    /// The chosen bundle ids in row order, de-duplicated.
    private func chosenAppBundleIDs() -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for popup in appPopups {
            guard let id = popup.selectedItem?.representedObject as? String else { continue }
            if seen.insert(id).inserted { result.append(id) }
        }
        return result
    }

    private func saveLockApps() {
        UserDefaults.standard.set(chosenAppBundleIDs(), forKey: "lockApps")
    }

    @objc private func addAppRowFromButton() {
        guard appRowsStack.arrangedSubviews.count < 8 else { return }
        // Pick the first running app not already chosen.
        let chosen = Set(chosenAppBundleIDs())
        var pick: String?
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                  let id = app.bundleIdentifier,
                  id != Bundle.main.bundleIdentifier,
                  !chosen.contains(id) else { continue }
            pick = id
            break
        }
        addAppRow(selecting: pick)
    }

    private func addAppRow(selecting bundleID: String?) {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.target = self
        popup.action = #selector(appChanged(_:))
        populateAppPopup(popup)

        if let id = bundleID {
            if !selectAppItem(popup, bundleID: id) {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                    let name = FileManager.default.displayName(atPath: url.path)
                        .replacingOccurrences(of: ".app", with: "")
                    insertAppItem(popup, bundleID: id, name: name,
                                  icon: NSWorkspace.shared.icon(forFile: url.path))
                    _ = selectAppItem(popup, bundleID: id)
                }
            }
        }

        let remove = NSButton(title: "", target: self, action: #selector(removeAppRow(_:)))
        remove.isBordered = false
        remove.image = NSImage(systemSymbolName: "minus.circle.fill", accessibilityDescription: "Remove app")
        remove.contentTintColor = .secondaryLabelColor
        remove.setAccessibilityLabel("Remove app")
        remove.setContentHuggingPriority(.required, for: .horizontal)

        popup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [popup, remove])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill   // let the popup take the spare width
        row.spacing = 8
        appRowsStack.addArrangedSubview(row)
        fullWidth(row, in: appRowsStack)

        saveLockApps()
        refreshLockInRows()
    }

    @objc private func removeAppRow(_ sender: NSButton) {
        guard let row = sender.superview as? NSStackView else { return }
        appRowsStack.removeArrangedSubview(row)
        row.removeFromSuperview()
        saveLockApps()
        refreshLockInRows()
        refreshStart()
    }

    /// Splits the site field on commas/whitespace, normalises each, de-duplicates.
    /// Returns nil if any entry is invalid.
    private func chosenDomains() -> [String]? {
        let parts = siteField.stringValue
            .components(separatedBy: CharacterSet(charactersIn: ", \t\n\r"))
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        var result: [String] = []
        for part in parts {
            guard let domain = LockIn.normaliseDomain(part) else { return nil }
            if seen.insert(domain).inserted { result.append(domain) }
        }
        return result
    }

    // MARK: - Code

    private func readSavedCode() -> String? {
        guard let raw = try? String(contentsOf: passcodeTextFile, encoding: .utf8) else { return nil }
        let digits = raw.filter { $0.isASCII && $0.isNumber }
        return digits.count == 40 ? digits : nil
    }

    private var textUnlockLabel: NSTextField?

    private func refreshCodeDisplay() {
        textUnlockLabel?.stringValue = FileManager.default.fileExists(atPath: textPhraseFile.path)
            ? "Text unlock: on" : "Text unlock: off"
        if CodeCustody.sessionActive {
            codeLabel.stringValue = "Hidden while a lock is running"
            codeLabel.textColor = .secondaryLabelColor
            copyButton.isEnabled = false
        } else if let code = readSavedCode() {
            codeLabel.stringValue = formatCode(code)
            codeLabel.textColor = .labelColor
            copyButton.isEnabled = true
        } else {
            codeLabel.stringValue = "No code saved yet"
            codeLabel.textColor = .secondaryLabelColor
            copyButton.isEnabled = false
        }
        codeDotsLabel?.isHidden = !codeLabel.isHidden
    }

    private func formatCode(_ code: String) -> String {
        // Blocks of 5, four blocks per line, two lines.
        var blocks: [String] = []
        var idx = code.startIndex
        while idx < code.endIndex {
            let end = code.index(idx, offsetBy: 5, limitedBy: code.endIndex) ?? code.endIndex
            blocks.append(String(code[idx..<end]))
            idx = end
        }
        let firstLine = blocks.prefix(4).joined(separator: " ")
        let secondLine = blocks.dropFirst(4).joined(separator: " ")
        return secondLine.isEmpty ? firstLine : firstLine + "\n" + secondLine
    }

    private func setCodeVisible(_ visible: Bool) {
        codeLabel.isHidden = !visible
        codeDotsLabel?.isHidden = visible
        codeShowButton.title = visible ? "Hide" : "Show"
        resizeWindowToFit()
    }

    @objc private func toggleCodeVisibility() {
        setCodeVisible(codeLabel.isHidden)
    }

    @objc private func copyCode() {
        guard !CodeCustody.sessionActive, let code = readSavedCode() else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(code, forType: .string)
        copyButton.title = "Copied"
        copyResetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.copyButton.title = "Copy" }
        }
        copyResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    @objc private func newCode() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Make a new code?"
        alert.informativeText = "Your current code will stop working, for the lock screen and for texting. Write the new one down."
        alert.addButton(withTitle: "New Code")
        alert.addButton(withTitle: "Cancel")
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }
        _ = generateAndSaveCode()
    }

    /// Makes a fresh 40-digit code and saves it (plain copy + passcode and text hashes).
    @discardableResult
    private func generateAndSaveCode() -> Bool {
        var code = ""
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<40 {
            code.append(String(Int.random(in: 0...9, using: &rng)))
        }

        ensureSupportDir()
        do {
            try code.write(to: passcodeTextFile, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: passcodeTextFile.path)
        } catch {
            showError("Couldn't save the code", error.localizedDescription)
            return false
        }

        let hash = sha256Hex(code)
        try? hash.write(to: hashFile, atomically: true, encoding: .utf8)
        try? hash.write(to: textPhraseFile, atomically: true, encoding: .utf8)

        refreshCodeDisplay()
        return true
    }

    // MARK: - Duration

    @objc private func durationSegmentChanged() {
        let index = durationSegments.selectedSegment
        switch index {
        case 0:
            selectedMinutes = 30
            previousSegment = 0
            durationSegments.setLabel("Custom…", forSegment: 3)
            refreshStart()
        case 1:
            selectedMinutes = 60
            previousSegment = 1
            durationSegments.setLabel("Custom…", forSegment: 3)
            refreshStart()
        case 2:
            selectedMinutes = 120
            previousSegment = 2
            durationSegments.setLabel("Custom…", forSegment: 3)
            refreshStart()
        case 3:
            presentCustomSheet()
        default:
            break
        }
    }

    private func durationText(_ total: Int) -> String {
        let h = total / 60
        let m = total % 60
        var parts: [String] = []
        if h > 0 { parts.append(h == 1 ? "1 hr" : "\(h) hrs") }
        if m > 0 { parts.append("\(m) min") }
        if parts.isEmpty { parts.append("0 min") }
        return parts.joined(separator: " ")
    }

    // MARK: - Custom duration sheet

    private func presentCustomSheet() {
        guard customSheet == nil else { return }

        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                             styleMask: [.titled],
                             backing: .buffered, defer: false)
        sheet.title = "Custom duration"
        sheet.isReleasedWhenClosed = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20)
        ])
        sheet.contentView = content

        let title = NSTextField(labelWithString: "Custom duration")
        title.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        stack.addArrangedSubview(title)

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6

        sheetHoursField = makeNumberField(max: 12)
        row.addArrangedSubview(sheetHoursField)
        sheetHoursStepper = makeStepper(min: 0, max: 12, increment: 1, wraps: false)
        sheetHoursStepper.target = self
        sheetHoursStepper.action = #selector(sheetHoursStepperChanged)
        row.addArrangedSubview(sheetHoursStepper)
        row.addArrangedSubview(label("hr"))

        sheetMinutesField = makeNumberField(max: 59)
        row.addArrangedSubview(sheetMinutesField)
        sheetMinutesStepper = makeStepper(min: 0, max: 59, increment: 5, wraps: false)
        sheetMinutesStepper.target = self
        sheetMinutesStepper.action = #selector(sheetMinutesStepperChanged)
        row.addArrangedSubview(sheetMinutesStepper)
        row.addArrangedSubview(label("min"))
        stack.addArrangedSubview(row)

        sheetCaption = caption("Between 1 minute and 12 hours.")
        sheetCaption.isHidden = true
        stack.addArrangedSubview(sheetCaption)

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 10

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelCustomSheet))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        buttons.addArrangedSubview(cancel)

        let ok = NSButton(title: "OK", target: self, action: #selector(confirmCustomSheet))
        ok.bezelStyle = .rounded
        ok.keyEquivalent = "\r"
        sheetOKButton = ok
        buttons.addArrangedSubview(ok)
        stack.addArrangedSubview(buttons)

        // Prefill with the current selection
        let h = selectedMinutes / 60
        let m = selectedMinutes % 60
        sheetHoursField.integerValue = h
        sheetHoursStepper.integerValue = h
        sheetMinutesField.integerValue = m
        sheetMinutesStepper.integerValue = m
        refreshSheetValidation()

        content.layoutSubtreeIfNeeded()
        let fitting = content.fittingSize
        sheet.setContentSize(NSSize(width: 300, height: fitting.height))

        customSheet = sheet
        window.beginSheet(sheet, completionHandler: nil)
    }

    private var sheetHours: Int { max(0, min(12, sheetHoursField.integerValue)) }
    private var sheetMinutes: Int { max(0, min(59, sheetMinutesField.integerValue)) }
    private var sheetTotalMinutes: Int { sheetHours * 60 + sheetMinutes }

    @objc private func sheetHoursStepperChanged() {
        sheetHoursField.integerValue = sheetHoursStepper.integerValue
        refreshSheetValidation()
    }

    @objc private func sheetMinutesStepperChanged() {
        sheetMinutesField.integerValue = sheetMinutesStepper.integerValue
        refreshSheetValidation()
    }

    private func refreshSheetValidation() {
        let total = sheetTotalMinutes
        let valid = total >= 1 && total <= 12 * 60
        sheetOKButton?.isEnabled = valid
        sheetCaption?.isHidden = valid
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === sheetHoursField {
            sheetHoursStepper.integerValue = sheetHours
            refreshSheetValidation()
        } else if field === sheetMinutesField {
            sheetMinutesStepper.integerValue = sheetMinutes
            refreshSheetValidation()
        } else if field === pomodoroFocusField {
            pomodoroFocusStepper.integerValue = pomodoroFocus
            refreshStart()
        } else if field === pomodoroBreakField {
            pomodoroBreakStepper.integerValue = pomodoroBreak
            refreshStart()
        } else if field === pomodoroRoundsField {
            pomodoroRoundsStepper.integerValue = pomodoroRounds
            refreshStart()
        } else if field === siteField {
            UserDefaults.standard.set(siteField.stringValue, forKey: "lockSite")
            refreshStart()
        }
    }

    @objc private func confirmCustomSheet() {
        let total = sheetTotalMinutes
        guard total >= 1 && total <= 12 * 60 else { return }
        selectedMinutes = total
        durationSegments.setLabel("Custom: " + durationText(total), forSegment: 3)
        durationSegments.selectedSegment = 3
        previousSegment = 3
        refreshStart()
        endCustomSheet()
    }

    @objc private func cancelCustomSheet() {
        durationSegments.selectedSegment = previousSegment
        endCustomSheet()
    }

    private func endCustomSheet() {
        guard let sheet = customSheet else { return }
        customSheet = nil
        window.endSheet(sheet)
        sheet.orderOut(nil)
    }

    // MARK: - Pomodoro

    private var pomodoroFocus: Int { max(5, min(120, pomodoroFocusField.integerValue)) }
    private var pomodoroBreak: Int { max(1, min(30, pomodoroBreakField.integerValue)) }
    private var pomodoroRounds: Int { max(1, min(12, pomodoroRoundsField.integerValue)) }

    @objc private func pomodoroFocusStepperChanged() {
        pomodoroFocusField.integerValue = pomodoroFocusStepper.integerValue
        refreshStart()
    }

    @objc private func pomodoroBreakStepperChanged() {
        pomodoroBreakField.integerValue = pomodoroBreakStepper.integerValue
        refreshStart()
    }

    @objc private func pomodoroRoundsStepperChanged() {
        pomodoroRoundsField.integerValue = pomodoroRoundsStepper.integerValue
        refreshStart()
    }

    @objc private func presetChanged() {
        let index = presetPopup.indexOfSelectedItem
        UserDefaults.standard.set(index, forKey: "pomodoroPreset")
        applyPreset(at: index, writeFields: true)
        customRow.isHidden = index != 4
        refreshStart()
        resizeWindowToFit()
    }

    /// Writes the preset's numbers into the fields/steppers (index 4 = Custom, no-op).
    private func applyPreset(at index: Int, writeFields: Bool) {
        guard writeFields, index >= 0 && index < Self.pomodoroPresets.count else { return }
        let preset = Self.pomodoroPresets[index]
        pomodoroFocusField.integerValue = preset.focus
        pomodoroFocusStepper.integerValue = preset.focus
        pomodoroBreakField.integerValue = preset.breakMinutes
        pomodoroBreakStepper.integerValue = preset.breakMinutes
        pomodoroRoundsField.integerValue = preset.rounds
        pomodoroRoundsStepper.integerValue = preset.rounds
    }

    // MARK: - Pomodoro suggestions

    private struct PomodoroPreset {
        let name: String
        let settings: String
        let focus: Int
        let breakMinutes: Int
        let rounds: Int
        let why: String
        let evidence: String
    }

    private static let pomodoroPresets: [PomodoroPreset] = [
        PomodoroPreset(
            name: "Classic",
            settings: "25 min focus · 5 min break · 4 rounds",
            focus: 25, breakMinutes: 5, rounds: 4,
            why: "The standard Pomodoro. Fixed breaks like these lowered fatigue and kept motivation higher than taking breaks whenever you felt like it.",
            evidence: "Tested in a study of students (Biwer et al., 2023, 24/6 min)"),
        PomodoroPreset(
            name: "Short sprints",
            settings: "12 min focus · 3 min break · 6 rounds",
            focus: 12, breakMinutes: 3, rounds: 6,
            why: "For days when it's hard to get started or your focus keeps slipping. Short fixed blocks did as well as the classic setup in the same study.",
            evidence: "Tested in the same study (Biwer et al., 2023, 12/3 min)"),
        PomodoroPreset(
            name: "Deep work",
            settings: "50 min focus · 10 min break · 3 rounds",
            focus: 50, breakMinutes: 10, rounds: 3,
            why: "For writing, coding or problem sets where 25 minutes cuts you off mid-thought. Longer breaks were linked to bigger performance gains, and draining work may need 10+ minutes to recover.",
            evidence: "Indirect: review of 22 studies on short breaks (Albulescu et al., 2022)"),
        PomodoroPreset(
            name: "52/17",
            settings: "52 min focus · 17 min break · 3 rounds",
            focus: 52, breakMinutes: 17, rounds: 3,
            why: "The average rhythm of the most productive users in one company's time-tracking data. Popular, but it's an observation, not an experiment.",
            evidence: "Weak: DeskTime user data, 2014, not peer reviewed")
    ]

    private struct ResearchSource {
        let title: String
        let summary: String
        let url: String
    }

    private static let researchSources: [ResearchSource] = [
        ResearchSource(
            title: "Biwer et al., 2023",
            summary: "Students studied with fixed breaks (24 min work / 6 min break, or 12 / 3) or took breaks whenever they wanted. Fixed breaks meant less fatigue and distraction and more concentration and motivation, and the same work got done in less time.",
            url: "https://pubmed.ncbi.nlm.nih.gov/36859717/"),
        ResearchSource(
            title: "Smits, Wenzel & de Bruin, 2025",
            summary: "Compared self-chosen, Pomodoro and Flowtime breaks. With Pomodoro breaks, fatigue rose and motivation fell faster than with self-chosen ones, but productivity and amount of work finished were the same.",
            url: "https://pmc.ncbi.nlm.nih.gov/articles/PMC12292963/"),
        ResearchSource(
            title: "Albulescu et al., 2022",
            summary: "Review of 22 studies (2,335 people) on breaks of 10 minutes or less. Breaks gave a small boost in energy and a small drop in fatigue. They didn't improve performance overall, only on less demanding tasks, and longer breaks were linked to bigger gains.",
            url: "https://pmc.ncbi.nlm.nih.gov/articles/PMC9432722/"),
        ResearchSource(
            title: "DeskTime, 2014",
            summary: "A time-tracking company found its most productive 10% of users averaged 52 minutes of work and 17 minutes of break. It's an average from their own data, not an experiment, and their 2021 repeat found 112 / 26.",
            url: "https://desktime.com/blog/52-17")
    ]

    private var suggestionsListView: NSView?
    private var researchView: NSView?

    @objc private func showSuggestions() {
        if let existing = suggestionsWindow {
            showSuggestionsPage(suggestionsListView)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 100),
                         styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        w.title = "Pomodoro Suggestions"
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: .darkAqua)
        suggestionsWindow = w

        // Page 1: the presets
        let list = makePage { stack in
            let headline = NSTextField(labelWithString: "Suggested settings")
            headline.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
            stack.addArrangedSubview(headline)
            for (index, preset) in Self.pomodoroPresets.enumerated() {
                stack.addArrangedSubview(makePresetCard(preset, tag: index))
            }
            let note = NSTextField(wrappingLabelWithString:
                "No study has found one best ratio. These are the setups with the most support.")
            note.font = NSFont.systemFont(ofSize: 12)
            note.textColor = .secondaryLabelColor
            note.preferredMaxLayoutWidth = 480
            stack.addArrangedSubview(note)
            stack.addArrangedSubview(makeBottomBar(
                back: #selector(closeSuggestions),
                trailingTitle: "See research", trailingAction: #selector(showResearch)))
        }
        suggestionsListView = list

        // Page 2: the research behind them
        researchView = makePage { stack in
            let headline = NSTextField(labelWithString: "What the research says")
            headline.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
            stack.addArrangedSubview(headline)
            for (index, source) in Self.researchSources.enumerated() {
                let titleRow = NSStackView()
                titleRow.orientation = .horizontal
                titleRow.alignment = .firstBaseline
                titleRow.spacing = 8
                let title = NSTextField(labelWithString: source.title)
                title.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
                titleRow.addArrangedSubview(title)
                let link = NSButton(title: "Read", target: self, action: #selector(openSource(_:)))
                link.isBordered = false
                link.font = NSFont.systemFont(ofSize: 12)
                link.contentTintColor = .linkColor
                link.tag = index
                titleRow.addArrangedSubview(link)
                stack.addArrangedSubview(titleRow)

                let body = NSTextField(wrappingLabelWithString: source.summary)
                body.font = NSFont.systemFont(ofSize: 12)
                body.textColor = .secondaryLabelColor
                body.preferredMaxLayoutWidth = 480
                stack.addArrangedSubview(body)
                stack.setCustomSpacing(16, after: body)
            }
            let bottom = NSTextField(wrappingLabelWithString:
                "Bottom line: plan your breaks in advance rather than waiting until you feel tired. Past that, the exact numbers matter less than finding a rhythm you can keep. If a setup feels draining, try longer blocks.")
            bottom.font = NSFont.systemFont(ofSize: 12)
            bottom.preferredMaxLayoutWidth = 480
            stack.addArrangedSubview(bottom)
            stack.addArrangedSubview(makeBottomBar(
                back: #selector(showSuggestionsList), trailingTitle: nil, trailingAction: nil))
        }

        showSuggestionsPage(list)

        // Position to the right of the launcher if it fits, else centered.
        if let screen = window.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            let launcher = window.frame
            let x = launcher.maxX + 12
            if x + w.frame.width <= visible.maxX {
                w.setFrameOrigin(NSPoint(x: x, y: max(visible.minY, launcher.maxY - w.frame.height)))
            } else {
                w.center()
            }
        } else {
            w.center()
        }
        w.makeKeyAndOrderFront(nil)
    }

    /// A page: a padded vertical stack filled by `build`.
    private func makePage(_ build: (NSStackView) -> Void) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20)
        ])
        build(stack)
        return content
    }

    /// Bottom row: Back on the left, an optional button on the right.
    private func makeBottomBar(back: Selector, trailingTitle: String?, trailingAction: Selector?) -> NSView {
        let backButton = NSButton(title: "Back", target: self, action: back)
        backButton.bezelStyle = .rounded
        backButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
        backButton.imagePosition = .imageLeading
        backButton.keyEquivalent = "\u{1b}"   // Esc
        var views: [NSView] = [backButton]
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        views.append(spacer)
        if let title = trailingTitle, let action = trailingAction {
            let b = NSButton(title: title, target: self, action: action)
            b.bezelStyle = .rounded
            views.append(b)
        }
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: 480).isActive = true
        return row
    }

    /// Swap the suggestions window's page, keeping its top edge where it is.
    private func showSuggestionsPage(_ page: NSView?) {
        guard let w = suggestionsWindow, let page = page, w.contentView !== page else { return }
        let top = w.frame.maxY
        w.contentView = page
        page.layoutSubtreeIfNeeded()
        let size = NSSize(width: 520, height: page.fittingSize.height)
        w.setContentSize(size)
        if w.isVisible { w.setFrameTopLeftPoint(NSPoint(x: w.frame.minX, y: top)) }
    }

    @objc private func showResearch() { showSuggestionsPage(researchView) }
    @objc private func showSuggestionsList() { showSuggestionsPage(suggestionsListView) }

    @objc private func closeSuggestions() {
        suggestionsWindow?.close()
        window.makeKeyAndOrderFront(nil)
    }

    private func makePresetCard(_ preset: PomodoroPreset, tag: Int) -> NSView {
        // Plain layered view: NSBox's content view collapses under Auto Layout
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 10
        box.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
        box.layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        box.layer?.borderWidth = 1
        box.translatesAutoresizingMaskIntoConstraints = false
        box.widthAnchor.constraint(equalToConstant: 480).isActive = true

        let leftStack = NSStackView()
        leftStack.orientation = .vertical
        leftStack.alignment = .leading
        leftStack.spacing = 4
        leftStack.translatesAutoresizingMaskIntoConstraints = false
        leftStack.widthAnchor.constraint(equalToConstant: 380).isActive = true  // lines up the Use buttons

        let titleLine = NSMutableAttributedString(
            string: preset.name,
            attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                         .foregroundColor: NSColor.labelColor])
        titleLine.append(NSAttributedString(
            string: "  " + preset.settings,
            attributes: [.font: NSFont.systemFont(ofSize: 13),
                         .foregroundColor: NSColor.secondaryLabelColor]))
        let titleLabel = NSTextField(labelWithAttributedString: titleLine)
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.maximumNumberOfLines = 0
        leftStack.addArrangedSubview(titleLabel)

        let whyLabel = NSTextField(wrappingLabelWithString: preset.why)
        whyLabel.font = NSFont.systemFont(ofSize: 12)
        whyLabel.textColor = .labelColor
        whyLabel.preferredMaxLayoutWidth = 370
        leftStack.addArrangedSubview(whyLabel)

        let evidenceLabel = NSTextField(wrappingLabelWithString: preset.evidence)
        evidenceLabel.font = NSFont.systemFont(ofSize: 11)
        evidenceLabel.textColor = .secondaryLabelColor
        evidenceLabel.preferredMaxLayoutWidth = 370
        leftStack.addArrangedSubview(evidenceLabel)

        let useButton = NSButton(title: "Use", target: self, action: #selector(usePreset(_:)))
        useButton.bezelStyle = .rounded
        useButton.tag = tag
        useButton.setContentHuggingPriority(.required, for: .horizontal)

        let row = NSStackView(views: [leftStack, useButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false

        box.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            row.topAnchor.constraint(equalTo: box.topAnchor, constant: 12),
            row.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -12)
        ])
        return box
    }

    @objc private func usePreset(_ sender: NSButton) {
        let index = sender.tag
        guard index >= 0 && index < Self.pomodoroPresets.count else { return }
        let preset = Self.pomodoroPresets[index]

        pomodoroFocusField.integerValue = preset.focus
        pomodoroFocusStepper.integerValue = preset.focus
        pomodoroBreakField.integerValue = preset.breakMinutes
        pomodoroBreakStepper.integerValue = preset.breakMinutes
        pomodoroRoundsField.integerValue = preset.rounds
        pomodoroRoundsStepper.integerValue = preset.rounds

        // Select the matching preset in the popup (match on focus/break/rounds).
        var matched = 4
        for (i, p) in Self.pomodoroPresets.enumerated() {
            if p.focus == preset.focus && p.breakMinutes == preset.breakMinutes && p.rounds == preset.rounds {
                matched = i
                break
            }
        }
        presetPopup.selectItem(at: matched)
        UserDefaults.standard.set(matched, forKey: "pomodoroPreset")
        customRow.isHidden = matched != 4
        refreshStart()
        resizeWindowToFit()

        suggestionsWindow?.close()
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func openSource(_ sender: NSButton) {
        let index = sender.tag
        guard index >= 0 && index < Self.researchSources.count,
              let url = URL(string: Self.researchSources[index].url) else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Until

    private func nextWholeHour() -> Date {
        let cal = Calendar.current
        let now = Date()
        let comps = cal.dateComponents([.year, .month, .day, .hour], from: now)
        let base = cal.date(from: comps) ?? now
        return base.addingTimeInterval(3600)
    }

    private func nextOccurrence(of date: Date) -> Date? {
        let cal = Calendar.current
        let comps = cal.dateComponents([.hour, .minute], from: date)
        return cal.nextDate(after: Date(),
                            matching: DateComponents(hour: comps.hour, minute: comps.minute),
                            matchingPolicy: .nextTime)
    }

    @objc private func untilPickerChanged() {
        refreshStart()
    }

    /// Moves the end time by the button's tag in minutes, landing on a multiple of 5
    @objc private func nudgeUntil(_ sender: NSButton) {
        guard let current = nextOccurrence(of: untilPicker.dateValue) else { return }
        var target = current.addingTimeInterval(TimeInterval(sender.tag * 60))
        let cal = Calendar.current
        let minute = cal.component(.minute, from: target)
        target = target.addingTimeInterval(TimeInterval(-(minute % 5) * 60))
        // Not in the past, and no more than 12 hours ahead (the lock's limit)
        let earliest = Date().addingTimeInterval(5 * 60)
        if target < earliest { target = earliest }
        if target > Date().addingTimeInterval(12 * 3600) { return }
        untilPicker.dateValue = target
        refreshStart()
    }

    /// "today · in 2 hr 5 min" / "tomorrow · in 9 hrs" next to the clock
    private func updateUntilRelative() {
        guard let label = untilRelativeLabel,
              let target = nextOccurrence(of: untilPicker.dateValue) else { return }
        let minutes = max(1, Int((target.timeIntervalSinceNow / 60).rounded(.up)))
        let day = Calendar.current.isDateInToday(target) ? "today" : "tomorrow"
        label.stringValue = "\(day) · in \(durationText(minutes))"
    }

    // MARK: - Start caption / button

    /// Sets startCaption and startButton.isEnabled for the current mode.
    private func refreshStart() {
        let (text, enabled) = startStatus()
        updateUntilRelative()
        startCaption.stringValue = text
        startButton.isEnabled = enabled
    }

    private func startStatus() -> (String, Bool) {
        let mode = currentMode
        var text = ""
        var enabled = true

        switch mode {
        case 0:
            // Timer
            let end = Date().addingTimeInterval(TimeInterval(selectedMinutes * 60))
            let formatter = DateFormatter()
            formatter.dateFormat = "h:mm a"
            text = "Ends \(formatter.string(from: end))"
        case 1:
            // Pomodoro
            let f = pomodoroFocus
            let b = pomodoroBreak
            let r = pomodoroRounds
            let total = r * f + (r - 1) * b
            if total > 12 * 60 {
                text = "Too long: 12 hours max"
                enabled = false
            } else {
                let end = Date().addingTimeInterval(TimeInterval(total * 60))
                let formatter = DateFormatter()
                formatter.dateFormat = "h:mm a"
                let roundsText = r == 1 ? "1 round" : "\(r) rounds"
                text = "\(roundsText) · \(durationText(total)) · ends \(formatter.string(from: end))"
            }
        case 2:
            // Until
            if let target = nextOccurrence(of: untilPicker.dateValue) {
                let seconds = Int(target.timeIntervalSinceNow)
                let valid = seconds >= 60 && seconds <= 12 * 3600
                let formatter = DateFormatter()
                formatter.dateFormat = "h:mm a"
                if valid {
                    text = "Ends \(formatter.string(from: target)) · in \(durationText(max(1, seconds / 60)))"
                } else {
                    text = "More than 12 hours away."
                    enabled = false
                }
            } else {
                text = ""
                enabled = false
            }
        default:
            break
        }

        // Lock-in checks apply to every mode.
        if enabled && lockMode == 1 {
            if let domains = chosenDomains() {
                let hasApp = !chosenAppBundleIDs().isEmpty
                if !hasApp && domains.isEmpty {
                    text = "Pick an app or a website"
                    enabled = false
                } else if !domains.isEmpty && selectedBrowserBundleID == nil {
                    text = "No supported browser installed"
                    enabled = false
                }
            } else {
                text = "Check the website list"
                enabled = false
            }
        }

        return (text, enabled)
    }

    // MARK: - Start lock

    /// Builds the lock-in arguments for the current stay-in mode, or nil if invalid.
    private func lockInArguments() -> [String]? {
        guard lockMode == 1 else { return [] }
        guard let domains = chosenDomains() else { return nil }
        var args: [String] = []
        var listed = Set<String>()
        for id in chosenAppBundleIDs() {
            args.append("--app")
            args.append(id)
            listed.insert(id)
        }
        if !domains.isEmpty {
            guard let browserID = selectedBrowserBundleID else { return nil }
            // A supported browser already picked as an app (e.g. Chrome) is the one the websites are
            // for; adding the menu's browser too (Safari by default) would allow a second browser
            let listedBrowser = listed.contains { SupportedBrowser.find($0) != nil }
            if !listedBrowser && !listed.contains(browserID) {
                args.append("--app")
                args.append(browserID)
            }
            for domain in domains {
                args.append("--site")
                args.append(domain)
            }
        }
        return args
    }

    @objc private func start() {
        var args: [String]
        switch currentMode {
        case 0:
            args = ["start", "\(selectedMinutes * 60)s"]
        case 1:
            let f = pomodoroFocus
            let b = pomodoroBreak
            let r = pomodoroRounds
            guard r * f + (r - 1) * b <= 12 * 60 else { return }
            args = ["pomodoro", "\(f)/\(b)x\(r)"]
        case 2:
            guard let target = nextOccurrence(of: untilPicker.dateValue) else { return }
            let seconds = Int(target.timeIntervalSinceNow)
            guard seconds >= 60 && seconds <= 12 * 3600 else { return }
            args = ["start", "\(seconds)s"]
        default:
            return
        }

        guard let lockIn = lockInArguments() else { return }
        args.append(contentsOf: lockIn)
        startLock(arguments: args)
    }

    private func startLock(arguments: [String]) {
        guard let cli = Bundle.main.url(forResource: "focuslock", withExtension: nil) else {
            showError("Couldn't start the lock", "FocusLock is missing its helper; reinstall it.")
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = [cli.path] + arguments
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        do {
            try proc.run()
        } catch {
            showError("Couldn't start the lock", error.localizedDescription)
            return
        }
        proc.waitUntilExit()

        if proc.terminationStatus != 0 {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = (String(data: data, encoding: .utf8) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            showError("Couldn't start the lock", output.isEmpty ? "The helper failed." : output)
            return
        }

        NSApp.terminate(nil)
    }

    private func showError(_ message: String, _ detail: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
