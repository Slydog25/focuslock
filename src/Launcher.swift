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

// Launcher window for FocusLock (shown when the app is opened with no lock active).

let passcodeTextFile = supportDir.appendingPathComponent("passcode.txt")

@MainActor
final class LauncherController: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate {
    private static var shared: LauncherController?

    private var window: NSWindow!

    // Code section
    private var codeLabel: NSTextField!
    private var copyButton: NSButton!
    private var newCodeButton: NSButton!
    private var copyResetWork: DispatchWorkItem?

    // Duration section
    private var durationSegments: NSSegmentedControl!
    private var durationButton: NSButton!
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
    private var pomodoroFocusField: NSTextField!
    private var pomodoroFocusStepper: NSStepper!
    private var pomodoroBreakField: NSTextField!
    private var pomodoroBreakStepper: NSStepper!
    private var pomodoroRoundsField: NSTextField!
    private var pomodoroRoundsStepper: NSStepper!
    private var pomodoroButton: NSButton!
    private var pomodoroCaption: NSTextField!

    // Until section
    private var untilPicker: NSDatePicker!
    private var untilButton: NSButton!
    private var untilCaption: NSTextField!
    private var untilTimer: Timer?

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
        // First run: make an emergency code so there's always a way out
        if !FileManager.default.fileExists(atPath: hashFile.path) && readSavedCode() == nil {
            generateAndSaveCode()
        }
        refreshCodeDisplay()
        // Default duration: 1 hr
        selectedMinutes = 60
        previousSegment = 1
        durationSegments.selectedSegment = 1
        refreshDuration()
        refreshUntil()
        untilTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshUntil()
                self?.refreshPomodoro()
            }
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

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24)
        ])
        w.contentView = content

        // 2. Emergency code
        stack.addArrangedSubview(sectionTitle("Emergency code"))

        codeLabel = NSTextField(labelWithString: "")
        codeLabel.font = NSFont.monospacedSystemFont(ofSize: 17, weight: .medium)
        codeLabel.isSelectable = true
        codeLabel.lineBreakMode = .byClipping
        codeLabel.maximumNumberOfLines = 2
        stack.addArrangedSubview(codeLabel)

        let codeButtons = NSStackView()
        codeButtons.orientation = .horizontal
        codeButtons.alignment = .centerY
        codeButtons.spacing = 10

        copyButton = makeButton(title: "Copy", symbol: "doc.on.doc",
                                action: #selector(copyCode))
        codeButtons.addArrangedSubview(copyButton)

        newCodeButton = makeButton(title: "New code", symbol: "arrow.clockwise",
                                   action: #selector(newCode))
        codeButtons.addArrangedSubview(newCodeButton)
        stack.addArrangedSubview(codeButtons)

        let codeCaption = caption("Give this to someone you trust. If they text it to you, the lock ends.")
        stack.addArrangedSubview(codeCaption)

        // 3. Lock for
        stack.addArrangedSubview(sectionTitle("Lock for"))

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
        stack.addArrangedSubview(segments)

        durationButton = NSButton(title: "Lock for 1 hr", target: self, action: #selector(startDurationLock))
        durationButton.bezelStyle = .rounded
        durationButton.keyEquivalent = "\r"
        stack.addArrangedSubview(durationButton)

        // 4. Pomodoro
        stack.addArrangedSubview(sectionTitle("Pomodoro"))

        let pomodoroRow = NSStackView()
        pomodoroRow.orientation = .horizontal
        pomodoroRow.alignment = .centerY
        pomodoroRow.spacing = 6

        pomodoroRow.addArrangedSubview(label("Focus"))
        pomodoroFocusField = makeNumberField(max: 120)
        pomodoroRow.addArrangedSubview(pomodoroFocusField)
        pomodoroFocusStepper = makeStepper(min: 5, max: 120, increment: 5, wraps: false)
        pomodoroFocusStepper.target = self
        pomodoroFocusStepper.action = #selector(pomodoroFocusStepperChanged)
        pomodoroRow.addArrangedSubview(pomodoroFocusStepper)
        pomodoroRow.addArrangedSubview(label("min"))

        pomodoroRow.addArrangedSubview(label("Break"))
        pomodoroBreakField = makeNumberField(max: 30)
        pomodoroRow.addArrangedSubview(pomodoroBreakField)
        pomodoroBreakStepper = makeStepper(min: 1, max: 30, increment: 1, wraps: false)
        pomodoroBreakStepper.target = self
        pomodoroBreakStepper.action = #selector(pomodoroBreakStepperChanged)
        pomodoroRow.addArrangedSubview(pomodoroBreakStepper)
        pomodoroRow.addArrangedSubview(label("min"))

        pomodoroRow.addArrangedSubview(label("Rounds"))
        pomodoroRoundsField = makeNumberField(max: 12)
        pomodoroRow.addArrangedSubview(pomodoroRoundsField)
        pomodoroRoundsStepper = makeStepper(min: 1, max: 12, increment: 1, wraps: false)
        pomodoroRoundsStepper.target = self
        pomodoroRoundsStepper.action = #selector(pomodoroRoundsStepperChanged)
        pomodoroRow.addArrangedSubview(pomodoroRoundsStepper)

        stack.addArrangedSubview(pomodoroRow)

        pomodoroButton = NSButton(title: "Start Pomodoro", target: self, action: #selector(startPomodoro))
        pomodoroButton.bezelStyle = .rounded
        stack.addArrangedSubview(pomodoroButton)

        pomodoroCaption = caption("")
        stack.addArrangedSubview(pomodoroCaption)

        // Defaults: 25 / 5 / 4
        pomodoroFocusField.integerValue = 25
        pomodoroFocusStepper.integerValue = 25
        pomodoroBreakField.integerValue = 5
        pomodoroBreakStepper.integerValue = 5
        pomodoroRoundsField.integerValue = 4
        pomodoroRoundsStepper.integerValue = 4
        refreshPomodoro()

        // 5. Lock until
        stack.addArrangedSubview(sectionTitle("Lock until"))

        untilPicker = NSDatePicker()
        untilPicker.datePickerStyle = .textFieldAndStepper
        untilPicker.datePickerElements = .hourMinute
        untilPicker.dateValue = nextWholeHour()
        untilPicker.target = self
        untilPicker.action = #selector(untilPickerChanged)
        stack.addArrangedSubview(untilPicker)

        untilButton = NSButton(title: "Lock until", target: self, action: #selector(startUntilLock))
        untilButton.bezelStyle = .rounded
        stack.addArrangedSubview(untilButton)

        untilCaption = caption("")
        stack.addArrangedSubview(untilCaption)

        // Footer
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
        footerRow.widthAnchor.constraint(equalTo: stack.widthAnchor,
                                         constant: -(stack.edgeInsets.left + stack.edgeInsets.right)).isActive = true

        // Size the window to fit the content
        content.layoutSubtreeIfNeeded()
        let fitting = content.fittingSize
        w.setContentSize(NSSize(width: 480, height: fitting.height))
    }

    // MARK: - Helpers

    private func sectionTitle(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: 13, weight: .bold)
        l.textColor = .secondaryLabelColor
        return l
    }

    private func caption(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: 11)
        l.textColor = .secondaryLabelColor
        return l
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
        if let code = readSavedCode() {
            codeLabel.stringValue = formatCode(code)
            codeLabel.textColor = .labelColor
            copyButton.isEnabled = true
        } else {
            codeLabel.stringValue = "No code saved yet"
            codeLabel.textColor = .secondaryLabelColor
            copyButton.isEnabled = false
        }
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

    @objc private func copyCode() {
        guard let code = readSavedCode() else { return }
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
            refreshDuration()
        case 1:
            selectedMinutes = 60
            previousSegment = 1
            durationSegments.setLabel("Custom…", forSegment: 3)
            refreshDuration()
        case 2:
            selectedMinutes = 120
            previousSegment = 2
            durationSegments.setLabel("Custom…", forSegment: 3)
            refreshDuration()
        case 3:
            presentCustomSheet()
        default:
            break
        }
    }

    private func refreshDuration() {
        durationButton.title = "Lock for " + durationText(selectedMinutes)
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

    @objc private func startDurationLock() {
        let total = selectedMinutes
        guard total >= 1 && total <= 12 * 60 else { return }
        startLock(seconds: total * 60)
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
            refreshPomodoro()
        } else if field === pomodoroBreakField {
            pomodoroBreakStepper.integerValue = pomodoroBreak
            refreshPomodoro()
        } else if field === pomodoroRoundsField {
            pomodoroRoundsStepper.integerValue = pomodoroRounds
            refreshPomodoro()
        }
    }

    @objc private func confirmCustomSheet() {
        let total = sheetTotalMinutes
        guard total >= 1 && total <= 12 * 60 else { return }
        selectedMinutes = total
        durationSegments.setLabel("Custom: " + durationText(total), forSegment: 3)
        durationSegments.selectedSegment = 3
        previousSegment = 3
        refreshDuration()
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
        refreshPomodoro()
    }

    @objc private func pomodoroBreakStepperChanged() {
        pomodoroBreakField.integerValue = pomodoroBreakStepper.integerValue
        refreshPomodoro()
    }

    @objc private func pomodoroRoundsStepperChanged() {
        pomodoroRoundsField.integerValue = pomodoroRoundsStepper.integerValue
        refreshPomodoro()
    }

    private func refreshPomodoro() {
        let f = pomodoroFocus
        let b = pomodoroBreak
        let r = pomodoroRounds
        let total = r * f + (r - 1) * b
        let tooLong = total > 12 * 60
        pomodoroButton.isEnabled = !tooLong
        if tooLong {
            pomodoroCaption.stringValue = "Too long: 12 hours max"
            return
        }
        let end = Date().addingTimeInterval(TimeInterval(total * 60))
        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm a"
        let roundsText = r == 1 ? "1 round" : "\(r) rounds"
        pomodoroCaption.stringValue = "\(roundsText) · \(durationText(total)) · ends \(formatter.string(from: end))"
    }

    @objc private func startPomodoro() {
        let f = pomodoroFocus
        let b = pomodoroBreak
        let r = pomodoroRounds
        guard r * f + (r - 1) * b <= 12 * 60 else { return }
        startLock(arguments: ["pomodoro", "\(f)/\(b)x\(r)"])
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
        refreshUntil()
    }

    private func refreshUntil() {
        guard let target = nextOccurrence(of: untilPicker.dateValue) else {
            untilButton.isEnabled = false
            untilCaption.stringValue = ""
            return
        }
        let seconds = Int(target.timeIntervalSinceNow)
        let valid = seconds >= 60 && seconds <= 12 * 3600

        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm a"
        untilButton.title = "Lock until " + formatter.string(from: target)
        untilButton.isEnabled = valid

        if valid {
            untilCaption.stringValue = "in " + durationText(max(1, seconds / 60))
        } else {
            untilCaption.stringValue = "More than 12 hours away."
        }
    }

    @objc private func startUntilLock() {
        guard let target = nextOccurrence(of: untilPicker.dateValue) else { return }
        let seconds = Int(target.timeIntervalSinceNow)
        guard seconds >= 60 && seconds <= 12 * 3600 else { return }
        startLock(seconds: seconds)
    }

    // MARK: - Start lock

    private func startLock(seconds: Int) {
        startLock(arguments: ["start", "\(seconds)s"])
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
