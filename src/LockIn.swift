// Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
// Pomodoro lock-in: during focus phases only one app (and optionally one website in it) may be used.
import AppKit
import Foundation
import ApplicationServices

let lockInFile = supportDir.appendingPathComponent("lockin")
let hiddenAppsFile = supportDir.appendingPathComponent("hiddenapps")
let debugLogFile = supportDir.appendingPathComponent("debug.log")

/// Thread-safe; creating one per line is slow. Milliseconds, so lock-start timings can be measured.
private let flLogFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()
private let flLogLock = NSLock()
/// debug.log is rotated to debug.log.1 past this size, so it can't grow without limit
let flLogMaxBytes: UInt64 = 1_000_000

/// Appends a timestamped line to debug.log in the support folder (for diagnosing lock-in problems).
/// Safe to call from any thread.
func flLog(_ message: String) {
    let line = "\(flLogFormatter.string(from: Date())) \(message)\n"
    flLogLock.lock()
    defer { flLogLock.unlock() }
    if let handle = try? FileHandle(forWritingTo: debugLogFile) {
        let size = handle.seekToEndOfFile()
        if size + UInt64(line.utf8.count) > flLogMaxBytes {
            try? handle.close()
            let old = supportDir.appendingPathComponent("debug.log.1")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: debugLogFile, to: old)
            try? line.write(to: debugLogFile, atomically: true, encoding: .utf8)
            return
        }
        handle.write(Data(line.utf8))
        try? handle.close()
    } else {
        try? line.write(to: debugLogFile, atomically: true, encoding: .utf8)
    }
}
let fullScreenAppsFile = supportDir.appendingPathComponent("fullscreenapps")

/// Browsers whose tabs FocusLock can read and redirect through AppleScript.
struct SupportedBrowser {
    let bundleID: String
    let name: String
    /// AppleScript name of a window's visible tab: Safari says "current tab", Chromium browsers "active tab".
    let tabProperty: String

    static let all: [SupportedBrowser] = [
        SupportedBrowser(bundleID: "com.apple.Safari", name: "Safari", tabProperty: "current tab"),
        SupportedBrowser(bundleID: "com.google.Chrome", name: "Chrome", tabProperty: "active tab"),
        SupportedBrowser(bundleID: "company.thebrowser.Browser", name: "Arc", tabProperty: "active tab"),
        SupportedBrowser(bundleID: "com.brave.Browser", name: "Brave", tabProperty: "active tab"),
        SupportedBrowser(bundleID: "com.microsoft.edgemac", name: "Edge", tabProperty: "active tab"),
        SupportedBrowser(bundleID: "com.vivaldi.Vivaldi", name: "Vivaldi", tabProperty: "active tab"),
    ]

    static func find(_ bundleID: String) -> SupportedBrowser? {
        all.first { $0.bundleID == bundleID }
    }
}

/// File "lockin", version 3: one entry per line.
///   mode allow|block   allow (default): only the listed apps and sites; block: everything but them
///   app <bundle id>    allow mode: the first app is the primary app
///   site <rule>        "example.com" or "example.com/path" (see FocusLockCore.normaliseSite)
///   keyword <word>     block mode: browser tabs whose address contains it are blocked
///   network on         block mode: the sites are also blocked system-wide by the netblock helper
/// Written by the CLI; used by any lock (start, until or pomodoro). Version 2 files (app/site lines
/// only) and the legacy format (line 1 bundle id, optional line 2 domain) are still read.
struct LockIn: Equatable {
    var blockMode = false
    let apps: [String]      // allow mode: bundle ids, first = primary; block mode: blocked apps
    let domains: [String]   // site rules; allow mode: empty = browsers unrestricted
    var keywords: [String] = []
    var network = false

    var primaryApp: String? { blockMode ? nil : apps.first }

    static let maxApps = 50
    static let maxSites = 100

    /// Unsupported browsers (whose tabs can't be checked) are refused when sites are restricted,
    /// unless every site rule is also blocked system-wide.
    var refusesUnsupportedBrowsers: Bool {
        if !blockMode { return !domains.isEmpty }
        if !keywords.isEmpty { return true }
        if domains.isEmpty { return false }
        return !network || domains.contains { $0.contains("/") }
    }

    func allowsApp(_ bundleID: String?) -> Bool {
        guard let bundleID = bundleID else { return false }
        if blockMode {
            if apps.contains(bundleID) { return false }
            if refusesUnsupportedBrowsers && LockIn.isUnsupportedBrowser(bundleID) { return false }
            return true
        }
        return apps.contains(bundleID)
    }

    /// Apps that can open web pages, from Launch Services. Looked up once per process.
    static let webBrowserIDs: Set<String> = {
        guard let url = URL(string: "https://example.com") else { return [] }
        return Set(NSWorkspace.shared.urlsForApplications(toOpen: url)
            .compactMap { Bundle(url: $0)?.bundleIdentifier })
    }()

    /// A web browser whose tabs FocusLock can't read or switch.
    static func isUnsupportedBrowser(_ bundleID: String) -> Bool {
        SupportedBrowser.find(bundleID) == nil && webBrowserIDs.contains(bundleID)
    }

    /// True when this browser's tabs are checked against the site rules.
    func restrictsSites(_ bundleID: String) -> Bool {
        guard SupportedBrowser.find(bundleID) != nil else { return false }
        if blockMode { return !domains.isEmpty || !keywords.isEmpty }
        return !domains.isEmpty && apps.contains(bundleID)
    }

    /// Anything for the website check to do at all.
    var checksSites: Bool { !domains.isEmpty || (blockMode && !keywords.isEmpty) }

    static func load() -> LockIn? {
        guard let str = try? String(contentsOf: lockInFile, encoding: .utf8) else { return nil }
        return parse(str)
    }

    /// Parses the lockin file's contents.
    static func parse(_ str: String) -> LockIn? {
        let lines = str.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let first = lines.first else { return nil }
        var apps: [String] = []
        var domains: [String] = []
        var keywords: [String] = []
        var block = false
        var network = false
        if first.contains(" ") {
            for line in lines {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                guard let kind = parts.first else { continue }
                let value = parts.dropFirst().joined(separator: " ")
                guard !value.isEmpty else { continue }
                switch kind {
                case "mode":
                    block = value == "block"
                case "app":
                    if !apps.contains(value) && apps.count < maxApps { apps.append(value) }
                case "site":
                    if let d = FocusLockCore.normaliseSite(value), !domains.contains(d), domains.count < maxSites {
                        domains.append(d)
                    }
                case "keyword":
                    let k = value.lowercased()
                    if k.count >= 3, !keywords.contains(k), keywords.count < maxSites { keywords.append(k) }
                case "network":
                    network = value == "on"
                default:
                    continue
                }
            }
        } else {
            // Legacy: line 1 bundle id, optional line 2 domain
            apps.append(first)
            if lines.count > 1, let d = normaliseDomain(lines[1]), !domains.contains(d) {
                domains.append(d)
            }
        }
        if block {
            guard !apps.isEmpty || !domains.isEmpty || !keywords.isEmpty else { return nil }
            return LockIn(blockMode: true, apps: apps, domains: domains, keywords: keywords, network: network)
        }
        // With websites set, a browser FocusLock can't read tabs from (e.g. Firefox) would be a way
        // around the website lock, so it isn't allowed even if it was listed
        if !domains.isEmpty {
            let usable = apps.filter { !isUnsupportedBrowser($0) }
            if !usable.isEmpty { apps = usable }
        }
        guard !apps.isEmpty else { return nil }
        return LockIn(apps: apps, domains: domains)
    }

    /// "https://www.Docs.Google.com/document/x" -> "docs.google.com". See normaliseDomain in Core.swift.
    static func normaliseDomain(_ input: String) -> String? { FocusLockCore.normaliseDomain(input) }

    /// Allow mode: true when the URL falls under an allowed rule (or no rule is set).
    /// Block mode: true unless it falls under a blocked rule or contains a blocked keyword.
    func allows(urlString: String) -> Bool {
        if blockMode {
            if domains.contains(where: { FocusLockCore.siteRule($0, matches: urlString) }) { return false }
            let lower = urlString.lowercased()
            // Keywords are checked in the address, not in FocusLock's own blocked page
            if !lower.hasPrefix("data:"), keywords.contains(where: { lower.contains($0) }) { return false }
            return true
        }
        guard !domains.isEmpty else { return true }
        return domains.contains { FocusLockCore.siteRule($0, matches: urlString) }
    }
}

// MARK: - Two-step button

/// A plain text button that asks for a second click within a few seconds before it acts, so an
/// emergency pass can't be used by a stray click.
final class ConfirmButton: NSButton {
    private let normalTitle: String
    private let confirmTitle: String
    private let onConfirm: () -> Void
    private var armedUntil = Date.distantPast

    init(title: String, confirmTitle: String, size: CGFloat, color: NSColor, symbol: String = "ticket",
         onConfirm: @escaping () -> Void) {
        self.normalTitle = title
        self.confirmTitle = confirmTitle
        self.onConfirm = onConfirm
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        font = NSFont.systemFont(ofSize: size)
        contentTintColor = color
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size - 1, weight: .regular))
        imagePosition = .imageLeading
        target = self
        action = #selector(clicked)
        setButtonType(.momentaryChange)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func clicked() {
        if Date() < armedUntil {
            armedUntil = .distantPast
            title = normalTitle
            onConfirm()
            return
        }
        armedUntil = Date().addingTimeInterval(4)
        title = confirmTitle
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.1) { [weak self] in
            guard let self = self, Date() >= self.armedUntil else { return }
            self.title = self.normalTitle
        }
    }
}

// MARK: - Session panel

/// A borderless panel that can take keyboard focus (needed for the code field).
final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// A circular progress ring: a faint track plus a rounded arc that starts at 12 o'clock and runs
/// clockwise. Optionally shows a centred SF Symbol.
final class ProgressRing: NSView {
    private let trackLayer = CAShapeLayer()
    private let arcLayer = CAShapeLayer()
    private let symbolView = NSImageView()
    private let lineWidth: CGFloat

    /// 0...1 of the ring filled; clamped.
    var progress: Double = 0 {
        didSet {
            let clamped = min(max(progress, 0), 1)
            arcLayer.strokeEnd = CGFloat(clamped)
        }
    }

    /// Colour of the progress arc.
    var tint: NSColor = .controlAccentColor {
        didSet { arcLayer.strokeColor = tint.cgColor }
    }

    /// Optional centred SF Symbol name (white, alpha 0.85).
    var symbolName: String? {
        didSet {
            guard let name = symbolName else {
                symbolView.image = nil
                symbolView.isHidden = true
                return
            }
            let config = NSImage.SymbolConfiguration(pointSize: lineWidth * 3, weight: .semibold)
            symbolView.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            symbolView.isHidden = false
        }
    }

    init(lineWidth: CGFloat) {
        self.lineWidth = lineWidth
        super.init(frame: .zero)
        wantsLayer = true

        trackLayer.fillColor = NSColor.clear.cgColor
        trackLayer.strokeColor = NSColor.white.withAlphaComponent(0.15).cgColor
        trackLayer.lineWidth = lineWidth
        layer?.addSublayer(trackLayer)

        arcLayer.fillColor = NSColor.clear.cgColor
        arcLayer.strokeColor = tint.cgColor
        arcLayer.lineWidth = lineWidth
        arcLayer.lineCap = .round
        arcLayer.strokeEnd = 0
        layer?.addSublayer(arcLayer)

        symbolView.translatesAutoresizingMaskIntoConstraints = false
        symbolView.contentTintColor = NSColor.white.withAlphaComponent(0.85)
        symbolView.imageScaling = .scaleProportionallyUpOrDown
        symbolView.isHidden = true
        addSubview(symbolView)
        NSLayoutConstraint.activate([
            symbolView.centerXAnchor.constraint(equalTo: centerXAnchor),
            symbolView.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let inset = lineWidth / 2
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let radius = min(rect.width, rect.height) / 2
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        // Start at 12 o'clock and go clockwise on screen. In an unflipped view y grows upward, so
        // clockwise means decreasing angle.
        let start = CGFloat.pi / 2
        let path = CGMutablePath()
        path.addArc(center: center, radius: radius, startAngle: start,
                    endAngle: start - 2 * .pi, clockwise: true)
        trackLayer.path = path
        arcLayer.path = path
        trackLayer.frame = bounds
        arcLayer.frame = bounds
    }
}

/// A small filled circle used as the status dot next to the phase label.
final class DotView: NSView {
    var color: NSColor = .controlAccentColor {
        didSet { layer?.backgroundColor = color.cgColor }
    }

    init(diameter: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        wantsLayer = true
        layer?.cornerRadius = diameter / 2
        layer?.backgroundColor = color.cgColor
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: diameter).isActive = true
        heightAnchor.constraint(equalToConstant: diameter).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// Small floating panel shown during pomodoro breaks and lock-in focus phases.
@MainActor
final class SessionPanel: NSPanel, NSTextFieldDelegate {
    // Borderless panels refuse key status by default; the code field needs it
    override var canBecomeKey: Bool { true }

    private let timeLabel = NSTextField(labelWithString: "")
    private let labelText = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let trackLabel = NSTextField(labelWithString: "")
    private let artworkView = NSImageView()
    private let ring = ProgressRing(lineWidth: 4)
    private let dot = DotView(diameter: 6)
    private let pillRing = ProgressRing(lineWidth: 2.5)
    private let separator = NSBox()
    private let prevButton: GlyphButton
    private let playPauseButton: GlyphButton
    private let nextButton: GlyphButton
    private let openSpotifyButton: NSButton
    private let unlockButton: NSButton
    private let codeArea = NSStackView()
    private let codeField = NSTextField()
    private let countLabel = NSTextField(labelWithString: "0 / 40")
    private let cancelButton: NSButton
    private let submitButton: NSButton
    private let errorLabel = NSTextField(labelWithString: "")
    private let stack = NSStackView()
    private let effect = NSVisualEffectView()

    // Minimise / collapsed pill
    private let minimiseButton: GlyphButton
    private let pillView = NSVisualEffectView()
    private let pillLabel = NSTextField(labelWithString: "")
    private let expandButton: GlyphButton
    private var isCollapsed = false
    private var minimiseHandler: ButtonHandler?
    private var contentContainer: NSView?
    private var expandHandler: ButtonHandler?
    private var lastTime = ""
    private var lastLabel = ""
    private var lastDetail = ""
    private var lastProgress: Double = 0
    private var lastIsBreak = false
    private var lastUnlockTitle = "Unlock…"

    private let onSubmitCode: (String) -> Bool
    /// Set by the lock: ends it with an emergency pass. The button shows only when one is left.
    var onUsePass: (() -> Void)?
    var passAvailable = false {
        didSet { passButton.isHidden = !passAvailable }
    }
    private lazy var passButton = ConfirmButton(title: "Use emergency pass", confirmTitle: "Click again to end the lock",
                                                size: 11, color: NSColor.white.withAlphaComponent(0.6)) { [weak self] in
        self?.onUsePass?()
    }
    private let onPrevious: () -> Void
    private let onPlayPause: () -> Void
    private let onNext: () -> Void
    private let onOpenSpotify: () -> Void

    private static let width: CGFloat = 300
    private static let pillWidth: CGFloat = 132
    private static let pillHeight: CGFloat = 32
    private static let accent = NSColor.controlAccentColor
    private static let breakTint = NSColor.systemGreen

    init(onSubmitCode: @escaping (String) -> Bool,
         onPrevious: @escaping () -> Void,
         onPlayPause: @escaping () -> Void,
         onNext: @escaping () -> Void,
         onOpenSpotify: @escaping () -> Void) {
        self.onSubmitCode = onSubmitCode
        self.onPrevious = onPrevious
        self.onPlayPause = onPlayPause
        self.onNext = onNext
        self.onOpenSpotify = onOpenSpotify

        self.prevButton = GlyphButton(symbol: "backward.fill", pointSize: 12,
                                      width: 26, height: 26) { onPrevious() }
        self.playPauseButton = GlyphButton(symbol: "play.fill", pointSize: 12,
                                           width: 26, height: 26) { onPlayPause() }
        self.nextButton = GlyphButton(symbol: "forward.fill", pointSize: 12,
                                      width: 26, height: 26) { onNext() }
        self.openSpotifyButton = NSButton(title: "Open Spotify", target: nil, action: nil)
        self.unlockButton = NSButton(title: "Unlock…", target: nil, action: nil)
        self.cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
        self.submitButton = NSButton(title: "Unlock", target: nil, action: nil)
        self.minimiseButton = GlyphButton(symbol: "chevron.up", pointSize: 11,
                                          width: 20, height: 20) {}
        self.expandButton = GlyphButton(symbol: "chevron.down", pointSize: 11,
                                        width: 20, height: 20) {}

        super.init(contentRect: NSRect(x: 0, y: 0, width: SessionPanel.width, height: 120),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)

        self.level = .floating
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        self.isMovableByWindowBackground = true
        self.hasShadow = true
        self.backgroundColor = .clear
        self.isOpaque = false
        self.isReleasedWhenClosed = false
        self.appearance = NSAppearance(named: .darkAqua)

        buildContent()
        layoutContent()
    }

    private func buildContent() {
        effect.material = .hudWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        effect.translatesAutoresizingMaskIntoConstraints = false

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: effect.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -14)
        ])

        // Header row: ring, time + label, minimise button
        ring.translatesAutoresizingMaskIntoConstraints = false
        ring.widthAnchor.constraint(equalToConstant: 44).isActive = true
        ring.heightAnchor.constraint(equalToConstant: 44).isActive = true
        ring.symbolName = "lock.fill"

        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 26, weight: .semibold)
        timeLabel.textColor = .white
        timeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        labelText.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        labelText.textColor = NSColor.white.withAlphaComponent(0.8)
        labelText.lineBreakMode = .byTruncatingTail
        labelText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let labelRow = NSStackView()
        labelRow.orientation = .horizontal
        labelRow.alignment = .centerY
        labelRow.spacing = 6
        labelRow.addArrangedSubview(dot)
        labelRow.addArrangedSubview(labelText)

        let textStack = NSStackView()
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.addArrangedSubview(timeLabel)
        textStack.addArrangedSubview(labelRow)

        minimiseButton.toolTip = "Minimise"
        minimiseButton.setAccessibilityLabel("Minimise")
        minimiseButton.alphaValue = 0.6
        // NSButton.target is weak, so the handlers are kept in properties
        minimiseHandler = ButtonHandler(action: { [weak self] in self?.collapse() })
        minimiseButton.target = minimiseHandler
        minimiseButton.action = #selector(ButtonHandler.fire)

        let headerSpacer = NSView()
        headerSpacer.translatesAutoresizingMaskIntoConstraints = false
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .top
        headerRow.spacing = 10
        headerRow.addArrangedSubview(ring)
        headerRow.addArrangedSubview(textStack)
        headerRow.addArrangedSubview(headerSpacer)
        headerRow.addArrangedSubview(minimiseButton)
        stack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalToConstant: 272).isActive = true

        detailLabel.font = NSFont.systemFont(ofSize: 12)
        detailLabel.textColor = NSColor.white.withAlphaComponent(0.6)
        detailLabel.maximumNumberOfLines = 2
        detailLabel.preferredMaxLayoutWidth = 272
        detailLabel.lineBreakMode = .byWordWrapping
        stack.addArrangedSubview(detailLabel)

        // Spotify row
        artworkView.translatesAutoresizingMaskIntoConstraints = false
        artworkView.wantsLayer = true
        artworkView.layer?.cornerRadius = 5
        artworkView.layer?.masksToBounds = true
        artworkView.imageScaling = .scaleProportionallyUpOrDown
        artworkView.isHidden = true
        artworkView.widthAnchor.constraint(equalToConstant: 28).isActive = true
        artworkView.heightAnchor.constraint(equalToConstant: 28).isActive = true

        trackLabel.font = NSFont.systemFont(ofSize: 12)
        trackLabel.textColor = NSColor.white.withAlphaComponent(0.85)
        trackLabel.maximumNumberOfLines = 1
        trackLabel.lineBreakMode = .byTruncatingTail
        trackLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spotifyRow = NSStackView()
        spotifyRow.orientation = .horizontal
        spotifyRow.alignment = .centerY
        spotifyRow.spacing = 6
        spotifyRow.addArrangedSubview(artworkView)
        spotifyRow.addArrangedSubview(trackLabel)
        spotifyRow.addArrangedSubview(prevButton)
        spotifyRow.addArrangedSubview(playPauseButton)
        spotifyRow.addArrangedSubview(nextButton)
        stack.addArrangedSubview(spotifyRow)

        openSpotifyButton.controlSize = .small
        openSpotifyButton.bezelStyle = .rounded
        openSpotifyButton.isHidden = true
        let openHandler = ButtonHandler(action: { [weak self] in self?.onOpenSpotify() })
        openSpotifyButton.target = openHandler
        openSpotifyButton.action = #selector(ButtonHandler.fire)
        objc_setAssociatedObject(openSpotifyButton, "handler", openHandler, .OBJC_ASSOCIATION_RETAIN)
        stack.addArrangedSubview(openSpotifyButton)

        // Thin separator above the unlock row
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.heightAnchor.constraint(equalToConstant: 1).isActive = true
        stack.addArrangedSubview(separator)
        separator.widthAnchor.constraint(equalToConstant: 272).isActive = true

        unlockButton.isBordered = false
        unlockButton.image = NSImage(systemSymbolName: "lock.open", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .regular))
        unlockButton.imagePosition = .imageLeading
        unlockButton.font = NSFont.systemFont(ofSize: 12)
        unlockButton.contentTintColor = NSColor.white.withAlphaComponent(0.7)
        let unlockHandler = ButtonHandler(action: { [weak self] in self?.revealCodeEntry() })
        unlockButton.target = unlockHandler
        unlockButton.action = #selector(ButtonHandler.fire)
        objc_setAssociatedObject(unlockButton, "handler", unlockHandler, .OBJC_ASSOCIATION_RETAIN)

        let unlockSpacer = NSView()
        unlockSpacer.translatesAutoresizingMaskIntoConstraints = false
        unlockSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let unlockRow = NSStackView()
        unlockRow.orientation = .horizontal
        unlockRow.alignment = .centerY
        unlockRow.spacing = 6
        unlockRow.addArrangedSubview(unlockSpacer)
        unlockRow.addArrangedSubview(unlockButton)
        stack.addArrangedSubview(unlockRow)
        unlockRow.widthAnchor.constraint(equalToConstant: 272).isActive = true

        // Code area
        codeArea.orientation = .vertical
        codeArea.alignment = .leading
        codeArea.spacing = 6
        codeArea.isHidden = true

        codeField.placeholderString = "40-digit code"
        codeField.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        codeField.delegate = self
        codeField.target = self
        codeField.action = #selector(submit)
        codeField.translatesAutoresizingMaskIntoConstraints = false
        codeField.widthAnchor.constraint(equalToConstant: 272).isActive = true
        codeArea.addArrangedSubview(codeField)

        countLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        countLabel.textColor = NSColor.white.withAlphaComponent(0.6)

        cancelButton.controlSize = .small
        cancelButton.bezelStyle = .rounded
        let cancelHandler = ButtonHandler(action: { [weak self] in self?.hideCodeEntry() })
        cancelButton.target = cancelHandler
        cancelButton.action = #selector(ButtonHandler.fire)
        objc_setAssociatedObject(cancelButton, "handler", cancelHandler, .OBJC_ASSOCIATION_RETAIN)

        submitButton.controlSize = .small
        submitButton.bezelStyle = .rounded
        let submitHandler = ButtonHandler(action: { [weak self] in self?.submit() })
        submitButton.target = submitHandler
        submitButton.action = #selector(ButtonHandler.fire)
        objc_setAssociatedObject(submitButton, "handler", submitHandler, .OBJC_ASSOCIATION_RETAIN)

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.addArrangedSubview(countLabel)
        row.addArrangedSubview(spacer)
        row.addArrangedSubview(cancelButton)
        row.addArrangedSubview(submitButton)
        codeArea.addArrangedSubview(row)

        errorLabel.font = NSFont.systemFont(ofSize: 11)
        errorLabel.textColor = .systemRed
        errorLabel.isHidden = true
        codeArea.addArrangedSubview(errorLabel)

        passButton.isHidden = true
        codeArea.addArrangedSubview(passButton)

        stack.addArrangedSubview(codeArea)
    }

    private func layoutContent() {
        let container = NSView(frame: .zero)
        contentContainer = container
        container.addSubview(effect)
        pinEffect()

        // Collapsed pill, same visual-effect style as the panel
        pillView.material = .hudWindow
        pillView.state = .active
        pillView.wantsLayer = true
        pillView.layer?.cornerRadius = 14
        pillView.layer?.masksToBounds = true
        pillView.translatesAutoresizingMaskIntoConstraints = false
        pillView.isHidden = true
        container.addSubview(pillView)
        NSLayoutConstraint.activate([
            pillView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            pillView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            pillView.topAnchor.constraint(equalTo: container.topAnchor),
            pillView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        pillLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        pillLabel.textColor = .white
        pillLabel.lineBreakMode = .byTruncatingTail
        pillLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pillLabel.translatesAutoresizingMaskIntoConstraints = false

        pillRing.translatesAutoresizingMaskIntoConstraints = false
        pillRing.widthAnchor.constraint(equalToConstant: 18).isActive = true
        pillRing.heightAnchor.constraint(equalToConstant: 18).isActive = true
        pillRing.symbolName = nil

        expandButton.toolTip = "Expand"
        expandButton.setAccessibilityLabel("Expand")
        expandButton.alphaValue = 0.6
        expandHandler = ButtonHandler(action: { [weak self] in self?.expand() })
        expandButton.target = expandHandler
        expandButton.action = #selector(ButtonHandler.fire)

        let pillRow = NSStackView()
        pillRow.orientation = .horizontal
        pillRow.alignment = .centerY
        pillRow.spacing = 6
        pillRow.translatesAutoresizingMaskIntoConstraints = false
        pillRow.addArrangedSubview(pillRing)
        pillRow.addArrangedSubview(pillLabel)
        let pillSpacer = NSView()
        pillSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        pillRow.addArrangedSubview(pillSpacer)
        pillRow.addArrangedSubview(expandButton)
        pillView.addSubview(pillRow)
        NSLayoutConstraint.activate([
            pillRow.leadingAnchor.constraint(equalTo: pillView.leadingAnchor, constant: 12),
            pillRow.trailingAnchor.constraint(equalTo: pillView.trailingAnchor, constant: -8),
            pillRow.centerYAnchor.constraint(equalTo: pillView.centerYAnchor)
        ])

        // Clicking anywhere on the pill expands it
        let pillClick = ClickableContainer()
        pillClick.translatesAutoresizingMaskIntoConstraints = false
        pillClick.onClick = { [weak self] in self?.expand() }
        pillView.addSubview(pillClick)
        NSLayoutConstraint.activate([
            pillClick.leadingAnchor.constraint(equalTo: pillView.leadingAnchor),
            pillClick.trailingAnchor.constraint(equalTo: pillView.trailingAnchor),
            pillClick.topAnchor.constraint(equalTo: pillView.topAnchor),
            pillClick.bottomAnchor.constraint(equalTo: pillView.bottomAnchor)
        ])

        self.contentView = container
        resizeToFit()
    }

    // MARK: Public API

    func update(title: String, subtitle: String, unlockTitle: String) {
        update(time: title, label: "", detail: subtitle, progress: 0, isBreak: false, unlockTitle: unlockTitle)
    }

    /// time: "24:13"; label: "Focus" or "Break · round 2 of 4"; detail: "Notes and Chrome · until 12:15 PM";
    /// progress: 0...1 of the current phase elapsed; isBreak tints the ring/dot green instead of accent blue.
    func update(time: String, label: String, detail: String, progress: Double, isBreak: Bool, unlockTitle: String) {
        lastTime = time
        lastLabel = label
        lastDetail = detail
        lastProgress = progress
        lastIsBreak = isBreak
        lastUnlockTitle = unlockTitle

        let tint = isBreak ? SessionPanel.breakTint : SessionPanel.accent
        timeLabel.stringValue = time
        labelText.stringValue = label
        detailLabel.stringValue = detail
        unlockButton.title = unlockTitle
        ring.progress = progress
        ring.tint = tint
        ring.symbolName = isBreak ? "cup.and.saucer.fill" : "lock.fill"
        dot.color = tint
        pillLabel.stringValue = time
        pillRing.progress = progress
        pillRing.tint = tint

        if !isVisible {
            positionTopRight()
            orderFrontRegardless()
        }
        // While collapsed only the pill's timer text changes; don't re-expand or resize to full size
        if isCollapsed { return }
        resizeToFit()
    }

    /// Album cover for the Spotify row; nil hides the thumbnail.
    func setArtwork(_ image: NSImage?) {
        artworkView.image = image
        artworkView.isHidden = image == nil
        if !isCollapsed { resizeToFit() }
    }

    func updateTrack(text: String, playing: Bool, spotifyRunning: Bool) {
        trackLabel.stringValue = text
        prevButton.isHidden = !spotifyRunning
        playPauseButton.isHidden = !spotifyRunning
        nextButton.isHidden = !spotifyRunning
        openSpotifyButton.isHidden = spotifyRunning
        setPlaying(playing)
        resizeToFit()
    }

    func setPlaying(_ playing: Bool) {
        let name = playing ? "pause.fill" : "play.fill"
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .bold)
        playPauseButton.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    func revealCodeEntry() {
        if isCollapsed { expand() }
        codeArea.isHidden = false
        unlockButton.isHidden = true
        orderFrontRegardless()
        makeKey()
        makeFirstResponder(codeField)
        resizeToFit()
    }

    func hideCodeEntry() {
        codeField.stringValue = ""
        countLabel.stringValue = "0 / 40"
        errorLabel.stringValue = ""
        errorLabel.isHidden = true
        codeArea.isHidden = true
        unlockButton.isHidden = false
        resizeToFit()
    }

    func hide() {
        hideCodeEntry()
        orderOut(nil)
    }

    // MARK: Layout

    private func positionTopRight() {
        guard let screen = NSScreen.screens.first else { return }
        let vf = screen.visibleFrame
        let size = frame.size
        let x = vf.maxX - size.width - 16
        let y = vf.maxY - size.height - 16
        setFrameOrigin(NSPoint(x: x, y: y))
    }

    /// The full layout's views are taken out of the window while collapsed (their fixed widths would
    /// otherwise force the window back to full size), so they're pinned again on expand.
    private func pinEffect() {
        guard let container = contentContainer else { return }
        NSLayoutConstraint.activate([
            effect.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            effect.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            effect.topAnchor.constraint(equalTo: container.topAnchor),
            effect.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
    }

    private func resizeToFit() {
        let newSize: NSSize
        if isCollapsed {
            newSize = NSSize(width: SessionPanel.pillWidth, height: SessionPanel.pillHeight)
        } else {
            stack.layoutSubtreeIfNeeded()
            let fitting = stack.fittingSize
            let height = max(1, fitting.height + 28)
            newSize = NSSize(width: SessionPanel.width, height: height)
        }
        // Keep the top-right corner anchored where it is, but never off screen
        var top = frame.maxY
        var right = frame.maxX
        if let vf = (screen ?? NSScreen.screens.first)?.visibleFrame {
            right = min(max(right, vf.minX + newSize.width), vf.maxX)
            top = min(max(top, vf.minY + newSize.height), vf.maxY)
        }
        let origin = NSPoint(x: right - newSize.width, y: top - newSize.height)
        setFrame(NSRect(origin: origin, size: newSize), display: true)
    }

    // MARK: Collapse / expand

    private func collapse() {
        guard !isCollapsed else { return }
        isCollapsed = true
        pillLabel.stringValue = lastTime
        pillRing.progress = lastProgress
        pillRing.tint = lastIsBreak ? SessionPanel.breakTint : SessionPanel.accent
        effect.removeFromSuperview()
        pillView.isHidden = false
        resizeToFit()
    }

    private func expand() {
        guard isCollapsed else { return }
        isCollapsed = false
        pillView.isHidden = true
        if let container = contentContainer {
            container.addSubview(effect, positioned: .below, relativeTo: pillView)
            pinEffect()
        }
        // Restore the full-size text from the last update
        timeLabel.stringValue = lastTime
        labelText.stringValue = lastLabel
        detailLabel.stringValue = lastDetail
        unlockButton.title = lastUnlockTitle
        ring.progress = lastProgress
        ring.tint = lastIsBreak ? SessionPanel.breakTint : SessionPanel.accent
        ring.symbolName = lastIsBreak ? "cup.and.saucer.fill" : "lock.fill"
        dot.color = lastIsBreak ? SessionPanel.breakTint : SessionPanel.accent
        resizeToFit()
    }

    // MARK: Actions

    func controlTextDidChange(_ obj: Notification) {
        let digits = codeField.stringValue.filter { $0.isNumber }
        let limited = String(digits.prefix(40))
        if codeField.stringValue != limited {
            codeField.stringValue = limited
        }
        countLabel.stringValue = "\(limited.count) / 40"
    }

    @objc private func submit() {
        let code = String(codeField.stringValue.filter { $0.isNumber })
        guard !code.isEmpty, codeField.isEnabled else { return }
        if onSubmitCode(code) {
            return
        }
        codeField.stringValue = ""
        countLabel.stringValue = "0 / 40"
        errorLabel.stringValue = "Wrong code. Try again in 10 seconds"
        errorLabel.isHidden = false
        codeField.isEnabled = false
        submitButton.isEnabled = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self = self else { return }
            self.codeField.isEnabled = true
            self.submitButton.isEnabled = true
            self.errorLabel.stringValue = ""
            self.errorLabel.isHidden = true
        }
    }
}

// MARK: - Lock-in cover


// MARK: - Full-screen control

/// Takes other apps out of full screen during lock-in and puts them back afterwards, via the
/// Accessibility API. Needs the Accessibility permission; callers check `isTrusted` first.
@MainActor
enum FullScreenControl {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Pids of regular apps that have a window matching a screen's size (i.e. a full-screen window),
    /// found across all Spaces via the window server. Excludes `excluding` and this process.
    // Full-screen apps each own a Space of type 4. CGWindowList can't tell those windows apart from
    // ordinary maximised ones, so ask the window server for its Spaces (private API, looked up at run time).
    private typealias MainConnFn = @convention(c) () -> Int32
    private typealias CopySpacesFn = @convention(c) (Int32) -> Unmanaged<CFArray>?

    struct FSWindow { let pid: pid_t; let windowID: UInt32; let spaceID: UInt64 }

    /// Every full-screen window (one per full-screen Space) owned by a regular app.
    nonisolated static func fullScreenWindows() -> [FSWindow] {
        guard let cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW),
              let connSym = dlsym(cg, "CGSMainConnectionID"),
              let copySym = dlsym(cg, "CGSCopyManagedDisplaySpaces") else { return [] }
        let conn = unsafeBitCast(connSym, to: MainConnFn.self)()
        let copy = unsafeBitCast(copySym, to: CopySpacesFn.self)
        guard let displays = copy(conn)?.takeRetainedValue() as? [[String: Any]] else { return [] }
        var result: [FSWindow] = []
        for display in displays {
            for space in display["Spaces"] as? [[String: Any]] ?? [] {
                guard (space["type"] as? Int) == 4 else { continue }
                let spaceID = (space["ManagedSpaceID"] as? NSNumber)?.uint64Value
                    ?? (space["id64"] as? NSNumber)?.uint64Value ?? 0
                // The window is usually in "fs_wid", but some full-screen desktops (older ones, and
                // Split View, which holds two windows) only list their windows as tiles
                var found: [(pid_t, UInt32)] = []
                if let pid = (space["pid"] as? NSNumber)?.int32Value,
                   let wid = (space["fs_wid"] as? NSNumber)?.uint32Value, wid != 0 {
                    found.append((pid, wid))
                }
                let tiles = (space["TileLayoutManager"] as? [String: Any])?["TileSpaces"] as? [[String: Any]] ?? []
                for tile in tiles {
                    guard let wid = ((tile["TileWindowID"] ?? tile["fs_wid"]) as? NSNumber)?.uint32Value, wid != 0,
                          let pid = ((tile["pid"] ?? space["pid"]) as? NSNumber)?.int32Value else { continue }
                    found.append((pid, wid))
                }
                for (pid, wid) in found where !result.contains(where: { $0.windowID == wid }) {
                    guard let app = NSRunningApplication(processIdentifier: pid),
                          app.activationPolicy == .regular else { continue }
                    result.append(FSWindow(pid: pid, windowID: wid, spaceID: spaceID))
                }
            }
        }
        return result
    }

    private typealias ActiveSpaceFn = @convention(c) (Int32) -> UInt64

    /// The window server's id for the Space currently shown, or 0 if it can't be read.
    nonisolated static func activeSpaceID() -> UInt64 {
        guard let cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW),
              let connSym = dlsym(cg, "CGSMainConnectionID"),
              let activeSym = dlsym(cg, "CGSGetActiveSpace") else { return 0 }
        let conn = unsafeBitCast(connSym, to: MainConnFn.self)()
        let active = unsafeBitCast(activeSym, to: ActiveSpaceFn.self)
        return active(conn)
    }

    /// True while the window is still one of the window server's full-screen windows.
    nonisolated static func isWindowFullScreen(_ windowID: UInt32) -> Bool {
        fullScreenWindows().contains { $0.windowID == windowID }
    }

    static func fullScreenPIDs(excluding: Set<pid_t>) -> [pid_t] {
        var result: [pid_t] = []
        for w in fullScreenWindows() where !excluding.contains(w.pid) && !result.contains(w.pid) {
            result.append(w.pid)
        }
        return result
    }

    private typealias RemoteTokenFn = @convention(c) (CFData) -> Unmanaged<AXUIElement>?
    private typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<UInt32>) -> AXError

    /// Accessibility elements for an app's windows on any Space, keyed by window id. The normal
    /// Accessibility API only lists windows on the current Space, so this walks the app's element
    /// ids directly (the same technique window switchers use). Stops once every wanted id is found.
    nonisolated static func windowElements(pid: pid_t, wanted: Set<UInt32>) -> [UInt32: AXUIElement] {
        let hi = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW)
        guard let remoteSym = dlsym(hi, "_AXUIElementCreateWithRemoteToken"),
              let getSym = dlsym(hi, "_AXUIElementGetWindow") else { return [:] }
        let remote = unsafeBitCast(remoteSym, to: RemoteTokenFn.self)
        let getWindow = unsafeBitCast(getSym, to: GetWindowFn.self)
        var found: [UInt32: AXUIElement] = [:]
        var token = Data(count: 20)
        token.withUnsafeMutableBytes { b in
            b.storeBytes(of: pid, toByteOffset: 0, as: Int32.self)
            b.storeBytes(of: Int32(0), toByteOffset: 4, as: Int32.self)
            b.storeBytes(of: Int32(0x636f636f), toByteOffset: 8, as: Int32.self)
        }
        let deadline = Date().addingTimeInterval(2)   // a hung app mustn't stall the lock
        for elementID: UInt64 in 0..<2000 where found.count < wanted.count && Date() < deadline {
            token.withUnsafeMutableBytes { $0.storeBytes(of: elementID, toByteOffset: 12, as: UInt64.self) }
            guard let element = remote(token as CFData)?.takeRetainedValue() else { continue }
            AXUIElementSetMessagingTimeout(element, 0.1)
            var wid: UInt32 = 0
            if getWindow(element, &wid) == .success, wanted.contains(wid) {
                found[wid] = element
            }
        }
        return found
    }

    private typealias SetFrontFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UInt32, UInt32) -> Int32
    private typealias PostEventFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> Int32
    private typealias GetProcessFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus

    /// Brings a specific window to the front and makes it key, even on another Space, so the user
    /// lands on that window's Space. Port of AltTab's Window.focus()/makeKeyWindow via SkyLight.
    nonisolated static func focusWindow(pid: pid_t, windowID: UInt32, element: AXUIElement?) -> Bool {
        guard let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW),
              let setFrontSym = dlsym(sl, "_SLPSSetFrontProcessWithOptions"),
              let postEventSym = dlsym(sl, "SLPSPostEventRecordTo") else { return false }
        let setFront = unsafeBitCast(setFrontSym, to: SetFrontFn.self)
        let postEvent = unsafeBitCast(postEventSym, to: PostEventFn.self)

        // GetProcessForPID is deprecated and unavailable in Swift, so look it up at run time
        let hi = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW)
        guard let getProcessSym = hi.flatMap({ dlsym($0, "GetProcessForPID") }) else { return false }
        let getProcess = unsafeBitCast(getProcessSym, to: GetProcessFn.self)

        var psn = ProcessSerialNumber()
        _ = getProcess(pid, &psn)

        _ = setFront(&psn, windowID, 0x200)   // 0x200 = userGenerated

        // Make-key-window event records: two 0xF8-byte buffers, the second flagged as the key window
        for keyFlag: UInt8 in [0x01, 0x02] {
            var buffer = [UInt8](repeating: 0, count: 0xF8)
            buffer[0x04] = 0xF8
            buffer[0x08] = keyFlag
            buffer[0x3a] = 0x10
            for i in 0x20..<0x30 { buffer[i] = 0xFF }
            buffer[0x3c] = UInt8(windowID & 0xFF)
            buffer[0x3d] = UInt8((windowID >> 8) & 0xFF)
            buffer[0x3e] = UInt8((windowID >> 16) & 0xFF)
            buffer[0x3f] = UInt8((windowID >> 24) & 0xFF)
            _ = postEvent(&psn, &buffer)
        }

        if let element = element {
            AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        }
        return true
    }

    /// Presses the app's "Exit Full Screen" menu item (View menu in most apps). Works even when the
    /// window's AXFullScreen attribute is ignored, as long as the app is frontmost.
    nonisolated static func exitViaMenu(pid: pid_t, enter: Bool = false) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var menuBarValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &menuBarValue) == .success,
              let menuBar = menuBarValue else { return false }
        let menuBarElement = menuBar as! AXUIElement
        var barItemsValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menuBarElement, kAXChildrenAttribute as CFString, &barItemsValue) == .success,
              let barItems = barItemsValue as? [AXUIElement] else { return false }
        for barItem in barItems {
            var menuValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(barItem, kAXChildrenAttribute as CFString, &menuValue) == .success,
                  let menus = menuValue as? [AXUIElement] else { continue }
            for menu in menus {
                var itemsValue: CFTypeRef?
                guard AXUIElementCopyAttributeValue(menu, kAXChildrenAttribute as CFString, &itemsValue) == .success,
                      let items = itemsValue as? [AXUIElement] else { continue }
                for item in items {
                    var enabledValue: CFTypeRef?
                    if AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &enabledValue) == .success,
                       let enabled = enabledValue as? Bool, !enabled { continue }
                    var titleValue: CFTypeRef?
                    let title = AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &titleValue) == .success
                        ? (titleValue as? String) : nil
                    let lower = title?.lowercased()
                    var isExit = lower == (enter ? "enter full screen" : "exit full screen")
                    // The shortcut fallback must not press the opposite item: when a window finishes
                    // going full screen just before this, Enter has become Exit (same Ctrl+Cmd+F)
                    let opposite = enter ? "exit full screen" : "enter full screen"
                    if !isExit, lower != opposite {
                        var charValue: CFTypeRef?
                        var modsValue: CFTypeRef?
                        let char = AXUIElementCopyAttributeValue(item, "AXMenuItemCmdChar" as CFString, &charValue) == .success
                            ? (charValue as? String) : nil
                        let mods = AXUIElementCopyAttributeValue(item, "AXMenuItemCmdModifiers" as CFString, &modsValue) == .success
                            ? (modsValue as? Int) : nil
                        if char?.uppercased() == "F", let mods = mods, (mods & 4) != 0 {
                            isExit = true
                        }
                    }
                    if isExit, AXUIElementPerformAction(item, kAXPressAction as CFString) == .success {
                        return true
                    }
                }
            }
        }
        return false
    }

    /// Posts Control+Command+F to the frontmost app, the standard toggle for full screen.
    nonisolated static func sendToggleFullScreenShortcut() {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        let flags: CGEventFlags = [.maskControl, .maskCommand]
        if let down = CGEvent(keyboardEventSource: source, virtualKey: 3, keyDown: true) {
            down.flags = flags
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(keyboardEventSource: source, virtualKey: 3, keyDown: false) {
            up.flags = flags
            up.post(tap: .cghidEventTap)
        }
    }

    /// The window server id of an Accessibility window element.
    nonisolated static func windowID(of element: AXUIElement) -> UInt32? {
        let hi = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW)
        guard let sym = dlsym(hi, "_AXUIElementGetWindow") else { return nil }
        var wid: UInt32 = 0
        return unsafeBitCast(sym, to: GetWindowFn.self)(element, &wid) == .success ? wid : nil
    }

    /// True if the app's focused window is `windowID`, so a menu command or shortcut acts on it.
    /// True once the window is actually showing (its desktop has finished switching in)
    nonisolated static func isWindowOnScreen(_ windowID: UInt32) -> Bool {
        guard let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(windowID))
                as? [[String: Any]], let w = info.first else { return false }
        return (w[kCGWindowIsOnscreen as String] as? Bool) ?? false
    }

    /// The app that has keyboard focus, asked live (NSWorkspace's value lags while the main thread is busy)
    nonisolated static func isFrontmost(pid: pid_t) -> Bool {
        let system = AXUIElementCreateSystemWide()
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &v) == .success,
              let app = v else { return false }
        var focusedPID: pid_t = 0
        AXUIElementGetPid(app as! AXUIElement, &focusedPID)
        return focusedPID == pid
    }

    nonisolated static func focusedWindowIs(pid: pid_t, windowID: UInt32) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let window = value else { return false }
        return self.windowID(of: window as! AXUIElement) == windowID
    }

    /// Switches to a window's Space by choosing it from the app's Window menu, the way a person
    /// would. Works for windows the direct focus call can't reach (e.g. Preview's second window).
    nonisolated static func focusViaWindowMenu(pid: pid_t, window: AXUIElement) -> Bool {
        var titleValue: CFTypeRef?
        let titleErr = AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleValue)
        guard titleErr == .success, let title = titleValue as? String, !title.isEmpty else {
            flLog("window menu: no title (AXError \(titleErr.rawValue))")
            return false
        }
        return focusViaWindowMenu(pid: pid, title: title)
    }

    nonisolated static func focusViaWindowMenu(pid: pid_t, title: String) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var barValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &barValue) == .success,
              let bar = barValue else { return false }
        var barItemsValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(bar as! AXUIElement, kAXChildrenAttribute as CFString, &barItemsValue) == .success,
              let barItems = barItemsValue as? [AXUIElement] else { return false }
        // The Window menu is usually last but one; search from the end
        for barItem in barItems.reversed() {
            var menusValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(barItem, kAXChildrenAttribute as CFString, &menusValue) == .success,
                  let menus = menusValue as? [AXUIElement] else { continue }
            for menu in menus {
                var itemsValue: CFTypeRef?
                guard AXUIElementCopyAttributeValue(menu, kAXChildrenAttribute as CFString, &itemsValue) == .success,
                      let items = itemsValue as? [AXUIElement] else { continue }
                // Exact title first; some apps add detail to the menu entry, e.g. Preview's "(Page 1 of 7)"
                var titled: [(AXUIElement, String)] = []
                for item in items {
                    var itemTitle: CFTypeRef?
                    if AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &itemTitle) == .success,
                       let t = itemTitle as? String {
                        titled.append((item, t))
                    }
                }
                // Preview's window title is "name – Page 2 of 7" but its menu entry is "name (Page 2 of 7)"
                let base = title.components(separatedBy: " \u{2013} ").first ?? title
                if let match = titled.first(where: { $0.1 == title })
                    ?? titled.first(where: { $0.1.hasPrefix(title + " (") })
                    ?? titled.first(where: { $0.1 == base || $0.1.hasPrefix(base + " (") }) {
                    return AXUIElementPerformAction(match.0, kAXPressAction as CFString) == .success
                }
            }
        }
        flLog("window menu: no item for a \(title.count)-char title")
        return false
    }

    /// Window elements from the app's own window list (fast, and titles are readable), for windows
    /// on the current Space; anything missing falls back to the remote-token search.
    nonisolated static func windowElementsFast(pid: pid_t, wanted: Set<UInt32>) -> [UInt32: AXUIElement] {
        var found: [UInt32: AXUIElement] = [:]
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var v: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v) == .success,
           let windows = v as? [AXUIElement] {
            for w in windows {
                if let wid = windowID(of: w), wanted.contains(wid) { found[wid] = w }
            }
        }
        let missing = wanted.subtracting(found.keys)
        if !missing.isEmpty {
            found.merge(windowElements(pid: pid, wanted: missing)) { a, _ in a }
        }
        return found
    }

    /// When a window's title can't be read (Accessibility won't give it for a window on another
    /// Space), choose each window entry in the app's Window menu in turn until `spaceID` is showing.
    nonisolated static func focusViaWindowMenuCycling(pid: pid_t, spaceID: UInt64) -> Bool {
        guard spaceID != 0 else { return false }
        return focusViaWindowMenuCycling(pid: pid, wait: 0.8) { activeSpaceID() == spaceID }
    }

    /// Same, until `reached` holds, waiting up to `wait` seconds after each menu choice.
    nonisolated static func focusViaWindowMenuCycling(pid: pid_t, wait: TimeInterval,
                                                     until reached: () -> Bool) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        func children(_ e: AXUIElement) -> [AXUIElement] {
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &v) == .success else { return [] }
            return v as? [AXUIElement] ?? []
        }
        func title(_ e: AXUIElement) -> String {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, kAXTitleAttribute as CFString, &v) == .success ? (v as? String ?? "") : ""
        }
        var barValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &barValue) == .success,
              let bar = barValue else { return false }
        let barItems = children(bar as! AXUIElement)
        // The Window menu: by name, else the one before Help (the usual layout)
        guard let windowBarItem = barItems.first(where: { title($0) == "Window" })
                ?? (barItems.count >= 2 ? barItems[barItems.count - 2] : nil),
              let menu = children(windowBarItem).first else { return false }
        let items = children(menu)
        // Window entries come after the last separator (an item with no title)
        guard let lastSeparator = items.lastIndex(where: { title($0).isEmpty }) else { return false }
        // Skip windows whose titles can be read: those are on the current desktop, not the one wanted.
        // Window "name – Page 2 of 7" shows in the menu as "name (Page 2 of 7)", so compare names.
        func name(_ t: String) -> String {
            var n = t.components(separatedBy: " \u{2013} ").first ?? t
            if n.hasSuffix(")"), let r = n.range(of: " (", options: .backwards) { n = String(n[..<r.lowerBound]) }
            return n
        }
        var windowsValue: CFTypeRef?
        let visibleNames = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsValue) == .success
            ? Set((windowsValue as? [AXUIElement] ?? []).map { name(title($0)) }.filter { !$0.isEmpty }) : []
        for item in items[(lastSeparator + 1)...] where !visibleNames.contains(name(title(item))) {
            guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else { continue }
            for _ in 0..<max(1, Int(wait * 10)) {
                if reached() { return true }
                usleep(100_000)
            }
        }
        return false
    }

    /// Presses the window's green full-screen button through Accessibility. Reaches windows on other
    /// desktops like the AXFullScreen attribute does, but goes through the button's own action, which
    /// some apps (Chrome) honour when they ignore the attribute for a window that isn't showing.
    @discardableResult
    nonisolated static func pressFullScreenButton(_ window: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(window, 0.5)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, "AXFullScreenButton" as CFString, &value) == .success,
              let button = value, CFGetTypeID(button) == AXUIElementGetTypeID() else { return false }
        return AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) == .success
    }

    /// Asks for a window to leave full screen and waits (polling every 10 ms) until the window server
    /// no longer lists it as full screen. Tries the AXFullScreen attribute, then the green button if
    /// the window is still full screen and the app hasn't started leaving it. Returns how it got out,
    /// or nil if it's still full screen at `deadline`. Safe to call off the main thread.
    nonisolated static func exitAndWait(_ window: AXUIElement, windowID: UInt32, deadline: Date) -> String? {
        func out(within seconds: TimeInterval) -> Bool {
            let end = min(deadline, Date().addingTimeInterval(seconds))
            repeat {
                if !fullScreenWindowIDs().contains(windowID) { return true }
                usleep(10_000)
            } while Date() < end
            return !fullScreenWindowIDs().contains(windowID)
        }
        if setFullScreen(window, false), out(within: 1.0) { return "ax" }
        // The button toggles, so press it only while the app still reports the window as full screen
        // (if it is on its way out already, pressing would send it back in)
        if Date() < deadline, isFullScreen(window), pressFullScreenButton(window), out(within: 1.0) { return "button" }
        if Date() < deadline, isFullScreen(window), setFullScreen(window, false), out(within: 1.0) { return "ax-retry" }
        return nil
    }

    /// Ids of every window that is currently full screen (one window-server query).
    nonisolated static func fullScreenWindowIDs() -> Set<UInt32> {
        Set(fullScreenWindows().map(\.windowID))
    }

    nonisolated static func isFullScreen(_ window: AXUIElement) -> Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &value) == .success
            && (value as? Bool) == true
    }

    @discardableResult
    nonisolated static func setFullScreen(_ window: AXUIElement, _ on: Bool) -> Bool {
        AXUIElementSetMessagingTimeout(window, 0.5)
        return AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString,
                                            on ? kCFBooleanTrue : kCFBooleanFalse) == .success
    }

    /// Returns true if at least one window was taken out of full screen.
    static func exitFullScreen(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var windows: [AXUIElement] = []
        var windowsError: AXError = .success
        var windowsValue: CFTypeRef?
        windowsError = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsValue)
        if windowsError == .success, let list = windowsValue as? [AXUIElement] {
            windows = list
        }
        // The focused and main windows may not appear in the windows list (e.g. on another Space)
        for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, attribute as CFString, &value) == .success,
               let window = value {
                let element = window as! AXUIElement
                if !windows.contains(where: { CFEqual($0, element) }) {
                    windows.append(element)
                }
            }
        }
        var changed = false
        for window in windows {
            var fullScreenValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &fullScreenValue) == .success,
                  let fullScreen = fullScreenValue as? Bool, fullScreen else { continue }
            if AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanFalse) == .success {
                changed = true
            }
        }
        NSLog("FocusLock FS: exitFullScreen pid %d windows %d (AXError %d) changed %@",
              pid, windows.count, windowsError.rawValue, changed ? "yes" : "no")
        return changed
    }

    static func enterFullScreen(pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var window: AXUIElement?
        var mainValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &mainValue) == .success,
           let main = mainValue {
            window = (main as! AXUIElement)
        } else {
            var windowsValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsValue) == .success,
               let windows = windowsValue as? [AXUIElement], let first = windows.first {
                window = first
            }
        }
        guard let target = window else {
            NSLog("FocusLock FS: enterFullScreen pid %d no window found", pid)
            return
        }
        let result = AXUIElementSetAttributeValue(target, "AXFullScreen" as CFString, kCFBooleanTrue)
        NSLog("FocusLock FS: enterFullScreen pid %d windows 1 (AXError %d)", pid, result.rawValue)
    }
}
