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

// Paged help / tutorial window for FocusLock.

import Cocoa

@MainActor
final class TutorialController: NSObject, NSWindowDelegate {
    static let shared = TutorialController()

    var onClose: (() -> Void)?

    private var window: NSWindow?
    private var didCenter = false

    private var symbolView: NSImageView!
    private var titleLabel: NSTextField!
    private var bodyLabel: NSTextField!
    private var actionRow: NSStackView!
    private var skipButton: NSButton!
    private var pageIndicator: NSTextField!
    private var backButton: NSButton!
    private var nextButton: NSButton!

    private var currentPage = 0

    private struct Page {
        let symbol: String
        let title: String
        let body: String
        let actions: [Action]
    }

    private struct Action {
        let title: String
        let handler: () -> Void
    }

    private let pages: [Page] = [
        Page(symbol: "lock.fill",
             title: "Welcome to FocusLock",
             body: "FocusLock covers your screen for a set time so you can focus.\n\nSpotify keeps playing, and you can still play, pause, skip and change the volume from the lock screen.",
             actions: []),
        Page(symbol: "key.fill",
             title: "Give your code to someone",
             body: "Give the 40-digit code to someone you trust, like a friend or parent, and don't keep a copy yourself. That way you can't just let yourself out.\n\nWhen you really need out, they text the code to you and the lock ends. New code makes a fresh one, and the old one stops working right away.\n\nThe code is in Settings, behind the Show button.",
             actions: []),
        Page(symbol: "timer",
             title: "Starting a lock",
             body: "Everything is on the Focus page, and it remembers your last setup, so next time it's one click on Start.\n\nHow long: Timer for a set length, Pomodoro for focus blocks with short breaks (your Mac is unlocked during a break, but ending early still needs the code), or Until a clock time. Up to 12 hours.\n\nWhat's locked: the whole screen, only the apps and websites you choose, or everything except the distractions you block.",
             actions: []),
        Page(symbol: "moon.stars.fill",
             title: "While you're locked",
             body: "Click the timer to switch between the countdown and the current time.\n\nYour battery is in the top-right corner. Cmd-Tab, Force Quit and the Dock are blocked, and the lock comes back if you restart your Mac.",
             actions: []),
        Page(symbol: "text.bubble.fill",
             title: "Getting out early",
             body: "Ask the person who has your code to text it to you. Any message with the code in it, from anyone, ends the lock within a few seconds.\n\nThe code can also be typed into the box at the bottom of the lock screen. A wrong code pauses the box for 10 seconds.",
             actions: []),
        Page(symbol: "macwindow.on.rectangle",
             title: "Apps, websites and distractions",
             body: "Only these apps keeps you in the apps you pick and hides the rest. Add a browser and some websites to keep its tabs on those sites.\n\nBlock distractions leaves everything open except the apps, websites, categories (such as social or video) and keywords you list. Blocked tabs are never closed, so unsaved work is safe; you're moved to another tab instead. The website blocker in Settings extends this to every browser.\n\nBoth modes need Accessibility to take other apps out of full screen, and macOS asks once to let FocusLock control your browser.",
             actions: [
                Action(title: "Allow Accessibility", handler: { TutorialController.requestAccessibility() })
             ]),
        Page(symbol: "calendar",
             title: "Profiles, schedules and history",
             body: "Profiles: save a setup, such as Study, from the Profiles menu on the Focus page and switch back to it in one click.\n\nSchedules: weekly locks that start by themselves, such as weekdays 9 to 12.\n\nHistory: your focus time, streak and past sessions.\n\nEmergency passes (Settings): up to 3 a week that end a lock without the code. Raising the number takes a week, so it can't get you out of a lock.",
             actions: []),
        Page(symbol: "gearshape.fill",
             title: "One-time setup",
             body: "Spotify control lets the lock screen play, pause and skip.\n\nText unlock needs Full Disk Access so FocusLock can read Messages. For green-bubble texts, also turn on iPhone Settings › Messages › Text Message Forwarding for this Mac.",
             actions: [
                Action(title: "Set Up Spotify Control", handler: { TutorialController.runSetup() }),
                Action(title: "Open Full Disk Access", handler: { TutorialController.openFullDiskAccess() })
             ])
    ]

    // MARK: - Public

    func show(page: Int = 0) {
        if window == nil {
            buildWindow()
        }
        guard let window = window else { return }
        go(to: page, animated: false)
        if !didCenter {
            window.center()
            didCenter = true
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Window

    private func buildWindow() {
        let w = TutorialWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 450),
                               styleMask: [.titled, .closable],
                               backing: .buffered, defer: false)
        w.title = "FocusLock Help"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.onKeyDown = { [weak self] event in
            self?.handleKey(event) ?? false
        }
        window = w

        let content = NSView()
        w.contentView = content

        // Symbol
        symbolView = NSImageView()
        symbolView.translatesAutoresizingMaskIntoConstraints = false
        symbolView.imageScaling = .scaleProportionallyUpOrDown
        symbolView.contentTintColor = .controlAccentColor
        content.addSubview(symbolView)

        // Title
        titleLabel = NSTextField(labelWithString: "")
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = NSFont.systemFont(ofSize: 22, weight: .semibold)
        titleLabel.alignment = .center
        titleLabel.textColor = .labelColor
        content.addSubview(titleLabel)

        // Body
        bodyLabel = NSTextField(wrappingLabelWithString: "")
        bodyLabel.translatesAutoresizingMaskIntoConstraints = false
        bodyLabel.font = NSFont.systemFont(ofSize: 14)
        bodyLabel.alignment = .center
        bodyLabel.textColor = .labelColor
        bodyLabel.maximumNumberOfLines = 0
        bodyLabel.preferredMaxLayoutWidth = 480
        content.addSubview(bodyLabel)

        // Action row
        actionRow = NSStackView()
        actionRow.translatesAutoresizingMaskIntoConstraints = false
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 10
        content.addSubview(actionRow)

        // Bottom bar
        skipButton = NSButton(title: "Skip", target: self, action: #selector(skipTapped))
        skipButton.translatesAutoresizingMaskIntoConstraints = false
        skipButton.isBordered = false
        skipButton.bezelStyle = .inline
        skipButton.setButtonType(.momentaryPushIn)
        skipButton.refusesFirstResponder = true
        content.addSubview(skipButton)

        pageIndicator = NSTextField(labelWithString: "")
        pageIndicator.translatesAutoresizingMaskIntoConstraints = false
        pageIndicator.font = NSFont.systemFont(ofSize: 12)
        pageIndicator.textColor = .secondaryLabelColor
        pageIndicator.alignment = .center
        content.addSubview(pageIndicator)

        backButton = NSButton(title: "Back", target: self, action: #selector(backTapped))
        backButton.translatesAutoresizingMaskIntoConstraints = false
        backButton.bezelStyle = .rounded
        content.addSubview(backButton)

        nextButton = NSButton(title: "Next", target: self, action: #selector(nextTapped))
        nextButton.translatesAutoresizingMaskIntoConstraints = false
        nextButton.bezelStyle = .rounded
        nextButton.keyEquivalent = "\r"
        content.addSubview(nextButton)

        NSLayoutConstraint.activate([
            symbolView.topAnchor.constraint(equalTo: content.topAnchor, constant: 32),
            symbolView.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            symbolView.widthAnchor.constraint(equalToConstant: 56),
            symbolView.heightAnchor.constraint(equalToConstant: 56),

            titleLabel.topAnchor.constraint(equalTo: symbolView.bottomAnchor, constant: 16),
            titleLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 32),
            titleLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -32),

            bodyLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 12),
            bodyLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 32),
            bodyLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -32),

            actionRow.topAnchor.constraint(equalTo: bodyLabel.bottomAnchor, constant: 16),
            actionRow.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            actionRow.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 32),
            actionRow.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -32),

            skipButton.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 32),
            skipButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),

            pageIndicator.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            pageIndicator.centerYAnchor.constraint(equalTo: skipButton.centerYAnchor),

            nextButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -32),
            nextButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),

            backButton.trailingAnchor.constraint(equalTo: nextButton.leadingAnchor, constant: -10),
            backButton.centerYAnchor.constraint(equalTo: nextButton.centerYAnchor)
        ])
    }

    // MARK: - Navigation

    private func go(to page: Int, animated: Bool) {
        let clamped = max(0, min(pages.count - 1, page))
        currentPage = clamped
        let p = pages[clamped]

        let apply = { [weak self] in
            guard let self = self else { return }
            let config = NSImage.SymbolConfiguration(pointSize: 44, weight: .regular)
            self.symbolView.image = NSImage(systemSymbolName: p.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            self.titleLabel.stringValue = p.title
            self.bodyLabel.stringValue = p.body

            for v in self.actionRow.arrangedSubviews {
                self.actionRow.removeArrangedSubview(v)
                v.removeFromSuperview()
            }
            for action in p.actions {
                let b = NSButton(title: action.title, target: nil, action: nil)
                b.bezelStyle = .rounded
                b.setButtonType(.momentaryPushIn)
                let handler = TutorialButtonHandler(action: action.handler)
                b.target = handler
                b.action = #selector(TutorialButtonHandler.fire)
                objc_setAssociatedObject(b, "handler", handler, .OBJC_ASSOCIATION_RETAIN)
                self.actionRow.addArrangedSubview(b)
            }
            self.actionRow.isHidden = p.actions.isEmpty

            self.pageIndicator.stringValue = "\(clamped + 1) of \(self.pages.count)"
            self.skipButton.isHidden = (clamped == self.pages.count - 1)
            self.backButton.isHidden = (clamped == 0)
            self.nextButton.title = (clamped == self.pages.count - 1) ? "Done" : "Next"
        }

        if animated {
            let fadeViews: [NSView] = [symbolView, titleLabel, bodyLabel, actionRow]
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.15
                for v in fadeViews { v.animator().alphaValue = 0 }
            }, completionHandler: {
                MainActor.assumeIsolated {
                    apply()
                    NSAnimationContext.runAnimationGroup({ ctx in
                        ctx.duration = 0.15
                        for v in fadeViews { v.animator().alphaValue = 1 }
                    }, completionHandler: nil)
                }
            })
        } else {
            apply()
            symbolView.alphaValue = 1
            titleLabel.alphaValue = 1
            bodyLabel.alphaValue = 1
            actionRow.alphaValue = 1
        }
    }

    private func next() {
        if currentPage >= pages.count - 1 {
            close()
        } else {
            go(to: currentPage + 1, animated: true)
        }
    }

    private func back() {
        guard currentPage > 0 else { return }
        go(to: currentPage - 1, animated: true)
    }

    private func close() {
        window?.close()
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 123: // left arrow
            back()
            return true
        case 124: // right arrow
            next()
            return true
        default:
            return false
        }
    }

    // MARK: - Actions

    @objc private func skipTapped() {
        close()
    }

    @objc private func backTapped() {
        back()
    }

    @objc private func nextTapped() {
        next()
    }

    // MARK: - Setup helpers

    private static func runSetup() {
        guard let exe = Bundle.main.executableURL else { return }
        let proc = Process()
        proc.executableURL = exe
        proc.arguments = ["--setup"]
        try? proc.run()
    }

    /// Shows macOS's Accessibility prompt; if access is already on, opens the settings pane instead.
    private static func requestAccessibility() {
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if AXIsProcessTrustedWithOptions(prompt) {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private static func openFullDiskAccess() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }
}

// MARK: - Window subclass

private final class TutorialWindow: NSWindow {
    var onKeyDown: ((NSEvent) -> Bool)?

    override func keyDown(with event: NSEvent) {
        if let handler = onKeyDown, handler(event) { return }
        super.keyDown(with: event)
    }
}

// MARK: - Button handler

private final class TutorialButtonHandler: NSObject {
    let action: () -> Void
    init(action: @escaping () -> Void) { self.action = action }
    @objc func fire() { action() }
}
