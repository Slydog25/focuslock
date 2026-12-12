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
import CryptoKit
import CoreImage
import IOKit.ps
import SQLite3
import AudioToolbox
import CoreAudio

// MARK: - Paths

let supportDir: URL = {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    return base.appendingPathComponent("FocusLock", isDirectory: true)
}()
let stateFile = supportDir.appendingPathComponent("end")
let pomodoroFile = supportDir.appendingPathComponent("pomodoro")
let hashFile = supportDir.appendingPathComponent("passcode.sha256")
let textPhraseFile = supportDir.appendingPathComponent("textphrase.sha256")
let msgRowIDFile = supportDir.appendingPathComponent("msgrowid")
let agentPlist = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/LaunchAgents/com.focuslock.agent.plist")

func sha256Hex(_ text: String) -> String {
    let digest = SHA256.hash(data: Data(text.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
}

func ensureSupportDir() {
    try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
}

// MARK: - Pomodoro

// File format: one line "FOCUS_SECS BREAK_SECS ROUNDS START_EPOCH". Phase maths lives in Core.swift.
extension Pomodoro {
    static func load() -> Pomodoro? {
        guard let str = try? String(contentsOf: pomodoroFile, encoding: .utf8) else { return nil }
        return parse(str)
    }
}

// MARK: - System volume

enum SystemVolume {
    static func defaultOutputDevice() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        guard status == noErr else { return nil }
        return deviceID
    }

    private static func volumeAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
    }

    private static func muteAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
    }

    static func get() -> Float? {
        guard let device = defaultOutputDevice() else { return nil }
        var address = volumeAddress()
        guard AudioObjectHasProperty(device, &address) else { return nil }

        var muteAddress = muteAddress()
        if AudioObjectHasProperty(device, &muteAddress) {
            var muted = UInt32(0)
            var muteSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(device, &muteAddress, 0, nil, &muteSize, &muted) == noErr,
               muted == 1 {
                return 0
            }
        }

        var value = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
        guard status == noErr else { return nil }
        return max(0, min(1, value))
    }

    static func set(_ v: Float) {
        guard let device = defaultOutputDevice() else { return }
        let clamped = max(0, min(1, v))

        var muteAddress = muteAddress()
        if AudioObjectHasProperty(device, &muteAddress) {
            var settable = DarwinBoolean(false)
            if AudioObjectIsPropertySettable(device, &muteAddress, &settable) == noErr,
               settable.boolValue {
                var muted = UInt32(clamped == 0 ? 1 : 0)
                let size = UInt32(MemoryLayout<UInt32>.size)
                AudioObjectSetPropertyData(device, &muteAddress, 0, nil, size, &muted)
            }
        }

        var address = volumeAddress()
        guard AudioObjectHasProperty(device, &address) else { return }
        var settable = DarwinBoolean(false)
        guard AudioObjectIsPropertySettable(device, &address, &settable) == noErr,
              settable.boolValue else { return }
        var value = Float32(clamped)
        let size = UInt32(MemoryLayout<Float32>.size)
        AudioObjectSetPropertyData(device, &address, 0, nil, size, &value)
    }
}

// MARK: - AppleScript helper

final class ScriptRunner {
    static let shared = ScriptRunner(label: "com.focuslock.script")
    /// The website lock gets its own queue, so a slow or hung Spotify script can't delay tab checks
    static let site = ScriptRunner(label: "com.focuslock.script.site")
    private let queue: DispatchQueue

    init(label: String) {
        queue = DispatchQueue(label: label)
    }

    /// Runs the script and calls `completion` on the main queue with its trimmed output, or nil if
    /// osascript failed, errored or took longer than 3 s. Callers must not treat nil as an empty result.
    func run(_ script: String, completion: @escaping (String?) -> Void) {
        queue.async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", script]
            let out = Pipe()
            proc.standardOutput = out
            proc.standardError = FileHandle.nullDevice
            // Read while it runs: a big result (a browser with many tabs) fills the pipe's buffer,
            // and osascript would block on it until the timeout killed it
            var data = Data()
            let reader = DispatchGroup()
            reader.enter()
            do {
                try proc.run()
            } catch {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                data = out.fileHandleForReading.readDataToEndOfFile()
                reader.leave()
            }
            let deadline = Date().addingTimeInterval(3)
            while proc.isRunning && Date() < deadline {
                usleep(10_000)
            }
            if proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
                _ = reader.wait(timeout: .now() + 1)
                DispatchQueue.main.async { completion(nil) }
                return
            }
            _ = reader.wait(timeout: .now() + 1)
            guard proc.terminationStatus == 0 else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let str = String(data: data, encoding: .utf8) ?? ""
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async { completion(trimmed) }
        }
    }
}

// MARK: - Text message watcher

final class TextWatcher {
    enum Status {
        case disabled
        case on
        case needsFullDiskAccess
    }

    private let queue = DispatchQueue(label: "com.focuslock.textwatch")
    private var timer: Timer?
    private var lastRowID: Int64?
    private var running = false
    private let onMatch: (String) -> Void
    private let onStatus: (Status) -> Void

    /// The text phrase hash from when the lock started (see SessionGuard), not the file on disk
    private let expectedHash: String?

    init(expectedHash: String?, onMatch: @escaping (String) -> Void, onStatus: @escaping (Status) -> Void) {
        self.expectedHash = expectedHash
        self.onMatch = onMatch
        self.onStatus = onStatus
    }

    private var dbPath: String {
        if let override = ProcessInfo.processInfo.environment["FOCUSLOCK_CHATDB"], !override.isEmpty {
            return override
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Messages/chat.db").path
    }

    func start() {
        guard expectedHash != nil else {
            onStatus(.disabled)
            return
        }
        lastRowID = loadBaseline()
        let t = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.poll()
        }
        timer = t
        poll()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func loadBaseline() -> Int64? {
        if let str = try? String(contentsOf: msgRowIDFile, encoding: .utf8),
           let v = Int64(str.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return v
        }
        // No baseline yet: start from the current max ROWID. If the DB can't be
        // opened or queried (e.g. no Full Disk Access), return nil and save
        // nothing so we never scan the whole history later.
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, db != nil else {
            sqlite3_close(db)
            return nil
        }
        sqlite3_busy_timeout(db, 1000)
        var maxRow: Int64?
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT IFNULL(MAX(ROWID),0) FROM message", -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW {
                maxRow = sqlite3_column_int64(stmt, 0)
            }
        }
        sqlite3_finalize(stmt)
        sqlite3_close(db)
        guard let value = maxRow else { return nil }
        saveBaseline(value)
        return value
    }

    private func saveBaseline(_ value: Int64) {
        try? "\(value)\n".write(to: msgRowIDFile, atomically: true, encoding: .utf8)
    }

    private func poll() {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.running { return }
            self.running = true
            defer { self.running = false }

            guard let expected = self.readExpectedHash() else {
                DispatchQueue.main.async { self.onStatus(.disabled) }
                return
            }

            var db: OpaquePointer?
            let openResult = sqlite3_open_v2(self.dbPath, &db, SQLITE_OPEN_READONLY, nil)
            guard openResult == SQLITE_OK, db != nil else {
                sqlite3_close(db)
                DispatchQueue.main.async { self.onStatus(.needsFullDiskAccess) }
                return
            }
            sqlite3_busy_timeout(db, 1000)

            // First successful open with no baseline: record the current max
            // ROWID and match nothing this poll.
            if self.lastRowID == nil {
                var maxStmt: OpaquePointer?
                var maxRow: Int64?
                if sqlite3_prepare_v2(db, "SELECT IFNULL(MAX(ROWID),0) FROM message", -1, &maxStmt, nil) == SQLITE_OK {
                    if sqlite3_step(maxStmt) == SQLITE_ROW {
                        maxRow = sqlite3_column_int64(maxStmt, 0)
                    }
                }
                sqlite3_finalize(maxStmt)
                sqlite3_close(db)
                guard let value = maxRow else {
                    DispatchQueue.main.async { self.onStatus(.needsFullDiskAccess) }
                    return
                }
                self.lastRowID = value
                self.saveBaseline(value)
                DispatchQueue.main.async { self.onStatus(.on) }
                return
            }

            let sql = "SELECT ROWID, text, attributedBody, is_from_me FROM message WHERE ROWID > ? ORDER BY ROWID LIMIT 500"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                sqlite3_finalize(stmt)
                sqlite3_close(db)
                DispatchQueue.main.async { self.onStatus(.needsFullDiskAccess) }
                return
            }
            sqlite3_bind_int64(stmt, 1, self.lastRowID ?? 0)

            var maxSeen = self.lastRowID ?? 0
            var matched: String?
            while sqlite3_step(stmt) == SQLITE_ROW {
                let rowID = sqlite3_column_int64(stmt, 0)
                if rowID > maxSeen { maxSeen = rowID }
                // Only messages someone else sent count: a message you send (from this Mac or a
                // synced iPhone) containing the code must not unlock
                if sqlite3_column_int64(stmt, 3) != 0 { continue }

                var text: String?
                if let cstr = sqlite3_column_text(stmt, 1) {
                    let s = String(cString: cstr)
                    if !s.isEmpty { text = s }
                }
                if text == nil, let blob = sqlite3_column_blob(stmt, 2) {
                    let len = Int(sqlite3_column_bytes(stmt, 2))
                    if len > 0 {
                        let data = Data(bytes: blob, count: len)
                        text = TextWatcher.decodeAttributedBody(data)
                    }
                }
                if let t = text, !t.isEmpty {
                    if let m = TextWatcher.matchedPhrase(in: t, expectedHash: expected) {
                        matched = m
                    }
                }
            }
            sqlite3_finalize(stmt)
            sqlite3_close(db)

            self.lastRowID = maxSeen
            self.saveBaseline(maxSeen)

            DispatchQueue.main.async {
                self.onStatus(.on)
                if let m = matched { self.onMatch(m) }
            }
        }
    }

    // Only the phrase's hash is stored, so "contains" means: some run of consecutive words in the
    // message, joined with spaces or with no spaces, hashes to it. Covers the phrase on its own,
    // the code with or without its 5-digit gaps, a doubled paste, and extra words or punctuation.
    static func messageContainsPhrase(_ text: String, expectedHash: String) -> Bool {
        matchedPhrase(in: text, expectedHash: expectedHash) != nil
    }

    /// The run of words that hashes to the phrase (see messageContainsPhrase), or nil.
    static func matchedPhrase(in text: String, expectedHash: String) -> String? {
        let edgePunctuation = CharacterSet.punctuationCharacters.union(.symbols)
        let words = normalisePhrase(text)
            .split(separator: " ")
            .map { String($0).trimmingCharacters(in: edgePunctuation) }
            .filter { !$0.isEmpty }
        let limit = min(words.count, 300)
        for i in 0..<limit {
            var spaced = ""
            var joined = ""
            for j in i..<min(limit, i + 64) {
                spaced += (j == i ? "" : " ") + words[j]
                joined += words[j]
                if sha256Hex(spaced) == expectedHash { return spaced }
                if sha256Hex(joined) == expectedHash { return joined }
            }
        }
        return nil
    }

    private func readExpectedHash() -> String? { expectedHash }

    // attributedBody blobs are typedstream archives of an NSAttributedString (see Core.swift)
    static func decodeAttributedBody(_ data: Data) -> String? {
        FocusLockCore.attributedBodyText(data)
    }
}

// MARK: - Window

final class LockWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - Pill button

final class PillButton: NSButton {
    private var trackingArea: NSTrackingArea?
    private var baseAlpha: CGFloat = 0.12
    private var hovered = false
    private var pressed = false

    init(symbol: String, pointSize: CGFloat, weight: NSFont.Weight = .semibold,
         width: CGFloat, height: CGFloat, tint: NSColor = .white,
         backgroundAlpha: CGFloat = 0.12, action: @escaping () -> Void) {
        super.init(frame: .zero)
        self.baseAlpha = backgroundAlpha
        configure(width: width, height: height, action: action)
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        self.image = image
        self.imagePosition = .imageOnly
        self.contentTintColor = tint
    }

    init(title: String, width: CGFloat, height: CGFloat, action: @escaping () -> Void) {
        super.init(frame: .zero)
        configure(width: width, height: height, action: action)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        self.attributedTitle = NSAttributedString(string: title, attributes: attrs)
        self.imagePosition = .noImage
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func configure(width: CGFloat, height: CGFloat, action: @escaping () -> Void) {
        self.isBordered = false
        self.wantsLayer = true
        self.focusRingType = .none
        self.setButtonType(.momentaryPushIn)
        self.translatesAutoresizingMaskIntoConstraints = false
        self.widthAnchor.constraint(equalToConstant: width).isActive = true
        self.heightAnchor.constraint(equalToConstant: height).isActive = true
        self.layer?.cornerRadius = height / 2
        self.layer?.masksToBounds = true
        self.layer?.backgroundColor = NSColor.white.withAlphaComponent(baseAlpha).cgColor
        let handler = ButtonHandler(action: action)
        self.target = handler
        self.action = #selector(ButtonHandler.fire)
        objc_setAssociatedObject(self, "handler", handler, .OBJC_ASSOCIATION_RETAIN)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = trackingArea { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        refreshBackground()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        refreshBackground()
    }

    override func mouseDown(with event: NSEvent) {
        pressed = true
        refreshBackground()
        super.mouseDown(with: event)
        pressed = false
        refreshBackground()
    }

    private func refreshBackground() {
        let alpha: CGFloat
        if pressed {
            alpha = 0.30
        } else if hovered {
            alpha = 0.22
        } else {
            alpha = baseAlpha
        }
        layer?.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
    }
}

// MARK: - Glyph button

final class GlyphButton: NSButton {
    private var trackingArea: NSTrackingArea?
    private var hovered = false

    init(symbol: String, pointSize: CGFloat, width: CGFloat, height: CGFloat,
         action: @escaping () -> Void) {
        super.init(frame: .zero)
        self.isBordered = false
        self.wantsLayer = true
        self.focusRingType = .none
        self.setButtonType(.momentaryPushIn)
        self.imagePosition = .imageOnly
        self.contentTintColor = .white
        self.alphaValue = 0.85
        self.translatesAutoresizingMaskIntoConstraints = false
        self.widthAnchor.constraint(equalToConstant: width).isActive = true
        self.heightAnchor.constraint(equalToConstant: height).isActive = true
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .bold)
        self.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        let handler = ButtonHandler(action: action)
        self.target = handler
        self.action = #selector(ButtonHandler.fire)
        objc_setAssociatedObject(self, "handler", handler, .OBJC_ASSOCIATION_RETAIN)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = trackingArea { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        alphaValue = 1.0
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        alphaValue = 0.85
    }

    override func mouseDown(with event: NSEvent) {
        alphaValue = 0.45
        super.mouseDown(with: event)
        alphaValue = hovered ? 1.0 : 0.85
    }
}

// MARK: - Padded text field

final class PaddedTextFieldCell: NSTextFieldCell {
    var leftInset: CGFloat = 14
    var rightInset: CGFloat = 46

    private func centeredRect(forBounds rect: NSRect) -> NSRect {
        let f = font ?? .systemFont(ofSize: 18)
        let h = ceil(f.ascender - f.descender + f.leading)
        let y = rect.minY + (rect.height - h) / 2
        let x = rect.minX + leftInset
        let w = max(0, rect.width - leftInset - rightInset)
        return NSRect(x: x, y: y, width: w, height: h)
    }

    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        return centeredRect(forBounds: rect)
    }

    override func titleRect(forBounds rect: NSRect) -> NSRect {
        return centeredRect(forBounds: rect)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        super.drawInterior(withFrame: centeredRect(forBounds: cellFrame), in: controlView)
    }

    override func edit(withFrame rect: NSRect, in controlView: NSView,
                       editor textObj: NSText, delegate: Any?, event: NSEvent?) {
        super.edit(withFrame: centeredRect(forBounds: rect),
                   in: controlView, editor: textObj, delegate: delegate, event: event)
    }

    override func select(withFrame rect: NSRect, in controlView: NSView,
                         editor textObj: NSText, delegate: Any?, start selStart: Int, length selLength: Int) {
        super.select(withFrame: centeredRect(forBounds: rect),
                     in: controlView, editor: textObj, delegate: delegate,
                     start: selStart, length: selLength)
    }
}

final class PaddedTextField: NSTextField {
    override class var cellClass: AnyClass? {
        get { PaddedTextFieldCell.self }
        set {}
    }
}

// MARK: - Clickable container

final class ClickableContainer: NSView {
    var onClick: (() -> Void)?

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    // Take clicks that land on the label inside, so they always reach mouseDown here
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}

// MARK: - Art background

final class ArtBackgroundView: NSView {
    let gradientLayer = CAGradientLayer()
    let artLayer = CALayer()
    let dimLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true

        gradientLayer.colors = [
            NSColor(red: 0.10, green: 0.11, blue: 0.16, alpha: 1).cgColor,
            NSColor(red: 0.02, green: 0.02, blue: 0.03, alpha: 1).cgColor
        ]
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
        gradientLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        gradientLayer.frame = bounds

        artLayer.contentsGravity = .resizeAspectFill
        artLayer.masksToBounds = true
        artLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        artLayer.frame = bounds

        dimLayer.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        dimLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        dimLayer.frame = bounds
        dimLayer.isHidden = true

        layer?.addSublayer(gradientLayer)
        layer?.addSublayer(artLayer)
        layer?.addSublayer(dimLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        artLayer.frame = bounds
        dimLayer.frame = bounds
        CATransaction.commit()
    }
}

// MARK: - App Delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    var windows: [LockWindow] = []
    var timer: Timer?
    var pollTimer: Timer?
    var endTime: Date = Date()
    var allowQuit = false

    // Main screen UI
    var countdownLabels: [NSTextField] = []
    var unlockNoteLabels: [NSTextField] = []
    var showClock: Bool = UserDefaults.standard.bool(forKey: "showClock")
    var mainWindow: LockWindow?
    var trackLabel: NSTextField!
    var openSpotifyButton: NSButton!
    var playPauseButton: GlyphButton?
    var isPlaying = false
    var volumeSlider: NSSlider?
    var volumeRow: NSStackView?
    var transportRow: NSStackView?
    // Hide the player controls while Spotify isn't running (only an explicit NOTRUNNING flips this)
    var spotifyRunning = true
    var volumeDraggingUntil: Date = .distantPast
    var volumeTimer: Timer?
    var passField: NSTextField!
    var passCountLabel: NSTextField!
    var errorLabel: NSTextField!
    var unlockButton: NSButton!
    var fieldDisabledUntil: Date = .distantPast
    var errorClearWork: DispatchWorkItem?

    // Text message unlock
    var textWatcher: TextWatcher?
    var textStatusLabel: NSTextField?
    var lastTextStatus: TextWatcher.Status = .disabled

    var session: SessionGuard?
    var lockStatusItem: LockStatusItem?
    var extendButtons: [NSButton] = []

    // Pomodoro
    var pomodoro: Pomodoro?
    var inBreak = false
    var focusTitleLabels: [NSTextField] = []

    // Lock screen restyle
    var lockStartedAt: Date?
    var clockLabels: [NSTextField] = []
    var progressFills: [NSLayoutConstraint] = []
    var progressTracks: [NSView] = []
    let progressTrackWidth: CGFloat = 320
    var coverContainer: NSView?

    // Session panel / lock-in
    var sessionPanel: SessionPanel?
    var lockIn: LockIn?
    var inLockIn = false
    var lastOpenAttempt = Date.distantPast
    var siteCheckInFlight = false
    var siteTimer: Timer?
    var lastAllowedTab: (window: Int, tab: Int, url: String)?
    var lastNewTabAt = Date.distantPast
    var allowedAppName: String?
    var allowedAppBundleID: String?
    var lastAllowedApp: String?
    // Apps lock-in hid, so they come back when focus ends
    // Bundle ids of apps lock-in hid, saved to disk so a restarted or killed lock can still bring them back
    var hiddenByLockIn: Set<String> = Set(
        ((try? String(contentsOf: hiddenAppsFile, encoding: .utf8)) ?? "")
            .split(whereSeparator: \.isNewline).map(String.init))
    // Bundle ids of apps lock-in took out of full screen, saved so they can be put back afterwards
    var fullScreenedByLockIn: Set<String> = Set(
        ((try? String(contentsOf: fullScreenAppsFile, encoding: .utf8)) ?? "")
            .split(whereSeparator: \.isNewline).map(String.init))
    var fullScreenExitInProgress = false
    var fullScreenExitGeneration = 0
    var fullScreenRetried = false
    /// Apps whose full-screen windows are still being taken out of full screen; hidden once done
    var fullScreenPendingPIDs: Set<pid_t> = []
    /// True once the slow desktop-by-desktop pass has started ("thorough" mode only)
    var fullScreenVisiting = false
    var needsWindowMenu: Set<pid_t> = []
    var exitMethodByPID: [pid_t: String] = [:]
    var termSource: DispatchSourceSignal?
    var nowPlayingInFlight = false
    // History: blocked apps and sites shown up during this session (kept across relaunches)
    var blockedAttempts = UserDefaults.standard.integer(forKey: "sessionAttempts")
    var lastAttemptAt: [String: Date] = [:]
    var lastEnforceLog = ""

    // Battery
    var batteryImageViews: [NSImageView] = []
    var batteryLabels: [NSTextField] = []
    var batteryTimer: Timer?

    // Album art
    var currentArtURL: String?
    var currentArt: NSImage?
    var blurredArt: CGImage?
    var artLayers: [CALayer] = []
    var dimLayers: [CALayer] = []
    var coverView: NSImageView?
    static let ciContext = CIContext()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Accessory apps may put windows over other apps' full-screen Spaces; regular apps may not
        NSApp.setActivationPolicy(.accessory)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.activate(ignoringOtherApps: true)
        NSApp.mainMenu = NSMenu()

        ensureSupportDir()
        // From here on the session is what this lock saw at the start, whatever happens on disk
        guard let session = SessionGuard.establish(), session.end > Date() else {
            cleanupAndExit(reopenLauncher: false)   // a lock that ran out while the Mac was off
        }
        self.session = session
        endTime = session.end
        lockStartedAt = session.start
        lockStatusItem = LockStatusItem(app: self)

        lockIn = session.lockIn
        if lockIn == nil {
            buildWindows()
            applyKiosk()
            mainWindow?.makeKeyAndOrderFront(nil)
            if let field = passField {
                mainWindow?.makeFirstResponder(field)
            }
        }
        tick()
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification,
                                               object: nil)
        // `focuslock unlock` and launchctl end the lock with SIGTERM: bring hidden apps back first,
        // then die by the signal as before (so launchd still restarts a lock that's killed by hand)
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                // Stop enforcing first, or the next tick re-hides what's being restored
                self.timer?.invalidate()
                self.stopSiteTimer()
                self.inLockIn = false
                self.fullScreenExitGeneration += 1
                self.fullScreenExitInProgress = false
                self.restoreAppsAfterLockIn()
                // Not a proper end (that goes through cleanupAndExit): come back once stopped
                if let s = self.session, s.end > Date() { s.scheduleRelaunch() }
            }
            // Give the unhide requests a moment to reach the apps before dying
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                signal(SIGTERM, SIG_DFL)
                raise(SIGTERM)
            }
        }
        term.resume()
        termSource = term

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(activeAppChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)

        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollNowPlaying() }
        }
        pollNowPlaying()

        refreshBattery()
        batteryTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshBattery() }
        }

        volumeTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.syncSystemVolume() }
        }
        syncSystemVolume()

        let watcher = TextWatcher(
            expectedHash: session.textHash,
            onMatch: { [weak self] phrase in
                Task { @MainActor in self?.cleanupAndExit(outcome: .text, token: phrase) }
            },
            onStatus: { [weak self] status in
                Task { @MainActor in self?.updateTextStatus(status) }
            }
        )
        textWatcher = watcher
        watcher.start()
    }

    func updateTextStatus(_ status: TextWatcher.Status) {
        lastTextStatus = status
        guard let label = textStatusLabel else { return }
        switch status {
        case .disabled:
            label.isHidden = true
        case .on:
            label.isHidden = false
            label.stringValue = "Text unlock: on"
        case .needsFullDiskAccess:
            label.isHidden = false
            label.stringValue = "Text unlock needs Full Disk Access for FocusLock"
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        return allowQuit ? .terminateNow : .terminateCancel
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // During a break or lock-in the app also becomes active just from clicking the panel, so the
        // code box only opens on a real reopen (applicationShouldHandleReopen) or the Unlock button.
        if !inBreak && !inLockIn {
            applyKiosk()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if inBreak || inLockIn {
            sessionPanel?.revealCodeEntry()
        }
        return false
    }

    @objc func activeAppChanged(_ notification: Notification) {
        Task { @MainActor in
            if self.inLockIn, let li = self.lockIn {
                if let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                   li.allowsApp(front) {
                    self.lastAllowedApp = front
                }
                self.enforceLockIn(li)
            }
        }
    }

    /// The allowed app to focus: the last allowed app the user was in if it's still allowed,
    /// else the primary app. In block mode there's no primary app: the last allowed app, if any.
    func focusApp(_ li: LockIn) -> String? {
        if let last = lastAllowedApp, li.allowsApp(last) {
            if !li.blockMode { return last }
            if NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == last }) { return last }
        }
        return li.primaryApp
    }

    func applyKiosk() {
        let desired: NSApplication.PresentationOptions = [.hideDock, .hideMenuBar,
                                                          .disableProcessSwitching,
                                                          .disableForceQuit,
                                                          .disableSessionTermination,
                                                          .disableHideApplication,
                                                          .disableAppleMenu]
        if NSApp.presentationOptions != desired {
            NSApp.presentationOptions = desired
        }
    }

    // MARK: State

    /// Ends the lock. `outcome` goes into the history; `token` (the code or phrase that ended it,
    /// or "pass") is handed to the website blocker so it lifts its block too.
    func cleanupAndExit(reopenLauncher: Bool = true, outcome: HistoryEntry.Outcome = .completed,
                        token: String? = nil) -> Never {
        if let s = session {
            SessionRecorder.record(files: s.files, start: s.start, end: Date(), outcome: outcome)
            Hooks.run("end", env: ["FOCUSLOCK_OUTCOME": outcome.rawValue,
                                   "FOCUSLOCK_LABEL": SessionInfo.parse(s.files[sessionInfoFile.path]).label ?? ""])
        }
        if let token = token { NetBlock.sendUnlock(token) }
        fullScreenExitGeneration += 1
        fullScreenExitInProgress = false
        stopSiteTimer()
        textWatcher?.stop()
        try? FileManager.default.removeItem(at: stateFile)
        try? FileManager.default.removeItem(at: pomodoroFile)
        try? FileManager.default.removeItem(at: lockInFile)
        try? FileManager.default.removeItem(at: sessionInfoFile)
        try? FileManager.default.removeItem(at: netblockRequestFile)
        if !hiddenByLockIn.isEmpty || !fullScreenedByLockIn.isEmpty {
            restoreAppsAfterLockIn()
            usleep(300_000)   // let the unhide requests reach the apps before exiting
        }
        try? FileManager.default.removeItem(at: msgRowIDFile)
        try? FileManager.default.removeItem(at: agentPlist)
        session?.finish()
        SessionGuard.clearSaved()
        if reopenLauncher { openLauncher() }
        allowQuit = true
        exit(0)
    }

    /// Brings the launcher window back once the lock is over, so the app doesn't seem to just quit.
    /// This process is the same app, so `open` needs -n to start a second copy (as the launcher).
    func openLauncher() {
        let me = ProcessInfo.processInfo.processIdentifier
        if let launcher = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == Bundle.main.bundleIdentifier && $0.processIdentifier != me
        }) {
            launcher.activate()
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-n", Bundle.main.bundlePath]
        try? proc.run()
        proc.waitUntilExit()   // `open` returns once the launch is handed off
    }

    // MARK: Windows

    @objc func screensChanged() {
        if inBreak || inLockIn { return }   // exitBreak() rebuilds the windows for the new screens
        buildWindows()
    }

    func buildWindows() {
        for w in windows { w.orderOut(nil) }
        windows.removeAll()
        countdownLabels.removeAll()
        unlockNoteLabels.removeAll()
        focusTitleLabels.removeAll()
        artLayers.removeAll()
        dimLayers.removeAll()
        batteryImageViews.removeAll()
        batteryLabels.removeAll()
        clockLabels.removeAll()
        progressFills.removeAll()
        progressTracks.removeAll()
        extendButtons.removeAll()
        coverView = nil
        coverContainer = nil
        mainWindow = nil
        playPauseButton = nil

        _ = lockStartDate()

        let uiScreen = NSScreen.screens.first
        for screen in NSScreen.screens {
            let w = LockWindow(contentRect: screen.frame, styleMask: [.borderless],
                               backing: .buffered, defer: false)
            // Shielding level sits above other apps' full-screen Spaces (.screenSaver does not)
            w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            w.backgroundColor = .black
            w.isReleasedWhenClosed = false
            w.isMovable = false
            w.hasShadow = false
            let isMain = (screen == uiScreen)
            w.contentView = buildContentView(isMain: isMain, safeTop: screen.safeAreaInsets.top)
            w.orderFrontRegardless()
            windows.append(w)
            if isMain {
                mainWindow = w
            }
        }
        applyArt()
        refreshBattery()
    }

    func buildContentView(isMain: Bool, safeTop: CGFloat) -> NSView {
        let root = NSView(frame: .zero)
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor

        let art = ArtBackgroundView(frame: .zero)
        art.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(art)
        NSLayoutConstraint.activate([
            art.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            art.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            art.topAnchor.constraint(equalTo: root.topAnchor),
            art.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        artLayers.append(art.artLayer)
        dimLayers.append(art.dimLayer)

        // Current time, top-left (mirrors the battery)
        let clockLabel = makeLabel("", size: 15, color: NSColor.white.withAlphaComponent(0.85))
        clockLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        applyShadow(clockLabel)
        clockLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(clockLabel)
        NSLayoutConstraint.activate([
            clockLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: safeTop > 0 ? safeTop + 14 : 28),
            clockLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28)
        ])
        clockLabels.append(clockLabel)

        // Battery indicator, top-right
        let batteryStack = NSStackView()
        batteryStack.orientation = .horizontal
        batteryStack.alignment = .centerY
        batteryStack.spacing = 6
        batteryStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(batteryStack)
        NSLayoutConstraint.activate([
            batteryStack.topAnchor.constraint(equalTo: root.topAnchor, constant: safeTop > 0 ? safeTop + 14 : 28),
            batteryStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -28)
        ])

        let batteryImage = NSImageView()
        batteryImage.translatesAutoresizingMaskIntoConstraints = false
        batteryImage.widthAnchor.constraint(equalToConstant: 36).isActive = true
        batteryImage.heightAnchor.constraint(equalToConstant: 20).isActive = true
        batteryImage.contentTintColor = .white
        batteryStack.addArrangedSubview(batteryImage)
        batteryImageViews.append(batteryImage)

        let batteryLabel = makeLabel("", size: 15, color: NSColor.white.withAlphaComponent(0.85))
        batteryLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        applyShadow(batteryLabel)
        batteryStack.addArrangedSubview(batteryLabel)
        batteryLabels.append(batteryLabel)

        func column(_ spacing: CGFloat) -> NSStackView {
            let s = NSStackView()
            s.orientation = .vertical
            s.alignment = .centerX
            s.spacing = spacing
            s.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(s)
            s.centerXAnchor.constraint(equalTo: root.centerXAnchor).isActive = true
            s.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -80).isActive = true
            return s
        }

        func makeCountdown(into stack: NSStackView) -> NSTextField {
            let countdown = makeLabel("00:00", size: 104, color: .white)
            countdown.font = NSFont.monospacedDigitSystemFont(ofSize: 104, weight: .thin)
            applyShadow(countdown)
            countdown.toolTip = "Click to switch between countdown and clock"
            let countdownContainer = ClickableContainer()
            countdownContainer.translatesAutoresizingMaskIntoConstraints = false
            countdown.translatesAutoresizingMaskIntoConstraints = false
            countdownContainer.addSubview(countdown)
            NSLayoutConstraint.activate([
                countdown.leadingAnchor.constraint(equalTo: countdownContainer.leadingAnchor),
                countdown.trailingAnchor.constraint(equalTo: countdownContainer.trailingAnchor),
                countdown.topAnchor.constraint(equalTo: countdownContainer.topAnchor),
                countdown.bottomAnchor.constraint(equalTo: countdownContainer.bottomAnchor)
            ])
            countdownContainer.onClick = { [weak self] in self?.toggleClock() }
            stack.addArrangedSubview(countdownContainer)
            countdownLabels.append(countdown)

            // Progress bar under the countdown
            let track = NSView()
            track.translatesAutoresizingMaskIntoConstraints = false
            track.wantsLayer = true
            track.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.15).cgColor
            track.layer?.cornerRadius = 2
            track.layer?.masksToBounds = true
            track.widthAnchor.constraint(equalToConstant: progressTrackWidth).isActive = true
            track.heightAnchor.constraint(equalToConstant: 4).isActive = true

            let fill = NSView()
            fill.translatesAutoresizingMaskIntoConstraints = false
            fill.wantsLayer = true
            fill.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.85).cgColor
            fill.layer?.cornerRadius = 2
            track.addSubview(fill)
            let fillWidth = fill.widthAnchor.constraint(equalToConstant: 0)
            fillWidth.isActive = true
            NSLayoutConstraint.activate([
                fill.leadingAnchor.constraint(equalTo: track.leadingAnchor),
                fill.topAnchor.constraint(equalTo: track.topAnchor),
                fill.bottomAnchor.constraint(equalTo: track.bottomAnchor)
            ])
            progressFills.append(fillWidth)
            progressTracks.append(track)
            stack.addArrangedSubview(track)
            stack.setCustomSpacing(18, after: countdownContainer)

            let unlockNote = makeLabel("", size: 17, color: NSColor.white.withAlphaComponent(0.7))
            applyShadow(unlockNote)
            stack.addArrangedSubview(unlockNote)
            unlockNoteLabels.append(unlockNote)
            stack.setCustomSpacing(0, after: track)
            return countdown
        }

        if isMain {
            // Three sections: timer at the top (clear of the notch), the player
            // centred in the space between, and emergency unlock along the bottom.

            // --- Header ---
            let header = column(4)
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: safeTop + 76).isActive = true

            let focusLabel = makeLabel("", size: 15, color: NSColor.white.withAlphaComponent(0.65))
            focusLabel.font = NSFont.systemFont(ofSize: 15, weight: .medium)
            focusLabel.textColor = NSColor.white.withAlphaComponent(0.65)
            applyShadow(focusLabel)
            header.addArrangedSubview(focusLabel)
            focusTitleLabels.append(focusLabel)
            _ = makeCountdown(into: header)

            // Adding time needs no code; it's never a way out (timer and "until" locks only)
            let extend = ConfirmButton(title: "Add 15 min", confirmTitle: "Click again to add 15 min",
                                       size: 12, color: NSColor.white.withAlphaComponent(0.5),
                                       symbol: "plus.circle") { [weak self] in
                self?.extendLock(by: 15 * 60)
            }
            extend.isHidden = !(session?.canExtend ?? false)
            header.addArrangedSubview(extend)
            extendButtons.append(extend)

            // --- Bottom: emergency unlock ---
            let bottom = column(10)
            bottom.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -44).isActive = true

            let emergency = makeLabel("Emergency unlock", size: 12, color: NSColor.white.withAlphaComponent(0.45))
            bottom.addArrangedSubview(emergency)

            let fieldContainer = NSView()
            fieldContainer.translatesAutoresizingMaskIntoConstraints = false
            fieldContainer.widthAnchor.constraint(equalToConstant: 400).isActive = true
            fieldContainer.heightAnchor.constraint(equalToConstant: 40).isActive = true

            let field = PaddedTextField()
            field.font = NSFont.monospacedSystemFont(ofSize: 17, weight: .regular)
            field.delegate = self
            field.isBordered = false
            field.drawsBackground = false
            field.wantsLayer = true
            field.focusRingType = .none
            field.textColor = .white
            field.alignment = .left
            field.cell?.isScrollable = true
            field.cell?.wraps = false
            field.cell?.usesSingleLineMode = true
            field.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
            field.layer?.cornerRadius = 20
            field.layer?.borderWidth = 1
            field.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
            field.placeholderAttributedString = NSAttributedString(
                string: "40-digit code",
                attributes: [.foregroundColor: NSColor.white.withAlphaComponent(0.35),
                             .font: NSFont.monospacedSystemFont(ofSize: 17, weight: .regular)])
            field.translatesAutoresizingMaskIntoConstraints = false
            field.target = self
            field.action = #selector(attemptUnlock)
            passField = field
            fieldContainer.addSubview(field)
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: fieldContainer.leadingAnchor),
                field.trailingAnchor.constraint(equalTo: fieldContainer.trailingAnchor),
                field.topAnchor.constraint(equalTo: fieldContainer.topAnchor),
                field.bottomAnchor.constraint(equalTo: fieldContainer.bottomAnchor)
            ])

            let unlock = GlyphButton(symbol: "arrow.right.circle.fill", pointSize: 24,
                                     width: 32, height: 32) { self.attemptUnlock() }
            unlockButton = unlock
            fieldContainer.addSubview(unlock)
            NSLayoutConstraint.activate([
                unlock.trailingAnchor.constraint(equalTo: fieldContainer.trailingAnchor, constant: -8),
                unlock.centerYAnchor.constraint(equalTo: fieldContainer.centerYAnchor)
            ])
            bottom.addArrangedSubview(fieldContainer)

            errorLabel = makeLabel("", size: 13, color: .systemRed)
            errorLabel.isHidden = true
            bottom.addArrangedSubview(errorLabel)

            // "0 / 40  ·  Text unlock: on" on one line
            let captionRow = NSStackView()
            captionRow.orientation = .horizontal
            captionRow.alignment = .centerY
            captionRow.spacing = 18
            captionRow.setHuggingPriority(.required, for: .horizontal)
            passCountLabel = makeLabel("0 / 40", size: 12, color: NSColor.white.withAlphaComponent(0.45))
            passCountLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            captionRow.addArrangedSubview(passCountLabel)
            let textStatus = makeLabel("", size: 12, color: NSColor.white.withAlphaComponent(0.45))
            textStatus.isHidden = true
            textStatusLabel = textStatus
            captionRow.addArrangedSubview(textStatus)
            bottom.addArrangedSubview(captionRow)
            bottom.setCustomSpacing(12, after: fieldContainer)
            if passButtonTitle != nil {
                let pass = ConfirmButton(title: "Use emergency pass", confirmTitle: "Click again to end the lock",
                                         size: 12, color: NSColor.white.withAlphaComponent(0.55)) { [weak self] in
                    self?.useEmergencyPass()
                }
                bottom.addArrangedSubview(pass)
            }
            updateTextStatus(lastTextStatus)

            if session?.passcodeHash == nil {
                passField.isEnabled = false
                unlockButton.isEnabled = false
                passCountLabel.stringValue = "No passcode set (run: focuslock passcode)"
            }

            // --- Player, centred between header and bottom ---
            let player = column(0)
            let gap = NSLayoutGuide()
            root.addLayoutGuide(gap)
            let centre = player.centerYAnchor.constraint(equalTo: gap.centerYAnchor, constant: -12)
            centre.priority = .defaultHigh
            NSLayoutConstraint.activate([
                gap.topAnchor.constraint(equalTo: header.bottomAnchor),
                gap.bottomAnchor.constraint(equalTo: bottom.topAnchor),
                centre,
                player.topAnchor.constraint(greaterThanOrEqualTo: header.bottomAnchor, constant: 28),
                player.bottomAnchor.constraint(lessThanOrEqualTo: bottom.topAnchor, constant: -28)
            ])

            let coverContainer = NSView()
            coverContainer.translatesAutoresizingMaskIntoConstraints = false
            coverContainer.wantsLayer = true
            coverContainer.layer?.masksToBounds = false
            coverContainer.layer?.shadowColor = NSColor.black.cgColor
            coverContainer.layer?.shadowOpacity = 0.5
            coverContainer.layer?.shadowRadius = 24
            coverContainer.layer?.shadowOffset = CGSize(width: 0, height: -8)
            let coverSide = coverContainer.widthAnchor.constraint(equalToConstant: 260)
            coverSide.priority = .init(740)   // may shrink on short screens
            coverSide.isActive = true
            coverContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
            // Never let a big artwork's own pixel size push the layout (it stretched the window)
            coverContainer.widthAnchor.constraint(lessThanOrEqualToConstant: 260).isActive = true
            for o in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
                coverContainer.setContentCompressionResistancePriority(.init(100), for: o)
                coverContainer.setContentHuggingPriority(.init(100), for: o)
            }
            coverContainer.heightAnchor.constraint(equalTo: coverContainer.widthAnchor).isActive = true
            coverContainer.isHidden = true
            self.coverContainer = coverContainer

            let cover = NSImageView()
            cover.focusRingType = .none
            cover.imageFrameStyle = .none
            cover.isEditable = false
            cover.refusesFirstResponder = true
            cover.translatesAutoresizingMaskIntoConstraints = false
            cover.imageScaling = .scaleProportionallyUpOrDown
            cover.wantsLayer = true
            cover.layer?.cornerRadius = 16
            cover.layer?.masksToBounds = true
            cover.isHidden = true
            coverView = cover
            coverContainer.addSubview(cover)
            NSLayoutConstraint.activate([
                cover.leadingAnchor.constraint(equalTo: coverContainer.leadingAnchor),
                cover.trailingAnchor.constraint(equalTo: coverContainer.trailingAnchor),
                cover.topAnchor.constraint(equalTo: coverContainer.topAnchor),
                cover.bottomAnchor.constraint(equalTo: coverContainer.bottomAnchor)
            ])
            player.addArrangedSubview(coverContainer)
            player.setCustomSpacing(24, after: coverContainer)

            trackLabel = makeLabel("Spotify isn't open", size: 20, color: .white)
            trackLabel.font = NSFont.systemFont(ofSize: 20, weight: .semibold)
            trackLabel.maximumNumberOfLines = 2
            trackLabel.lineBreakMode = .byWordWrapping
            trackLabel.alignment = .center
            trackLabel.preferredMaxLayoutWidth = 420
            applyShadow(trackLabel)
            player.addArrangedSubview(trackLabel)
            player.setCustomSpacing(26, after: trackLabel)

            let transport = NSStackView()
            transport.orientation = .horizontal
            transport.alignment = .centerY
            transport.spacing = 56

            let prev = GlyphButton(symbol: "backward.fill", pointSize: 30,
                                   width: 56, height: 56) { self.spotify("tell application \"Spotify\" to previous track") }
            transport.addArrangedSubview(prev)

            let playPause = GlyphButton(symbol: "play.fill", pointSize: 44,
                                        width: 72, height: 72) { self.togglePlayPause() }
            playPauseButton = playPause
            transport.addArrangedSubview(playPause)

            let next = GlyphButton(symbol: "forward.fill", pointSize: 30,
                                   width: 56, height: 56) { self.spotify("tell application \"Spotify\" to next track") }
            transport.addArrangedSubview(next)

            player.addArrangedSubview(transport)
            player.setCustomSpacing(18, after: transport)
            transportRow = transport
            transport.isHidden = !spotifyRunning

            let volumeRow = NSStackView()
            volumeRow.orientation = .horizontal
            volumeRow.alignment = .centerY
            volumeRow.spacing = 12

            let volLow = NSImageView()
            volLow.translatesAutoresizingMaskIntoConstraints = false
            volLow.contentTintColor = NSColor.white.withAlphaComponent(0.6)
            volLow.image = NSImage(systemSymbolName: "speaker.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular))
            volumeRow.addArrangedSubview(volLow)

            let slider = NSSlider(value: 50, minValue: 0, maxValue: 100, target: nil, action: nil)
            slider.trackFillColor = NSColor.white.withAlphaComponent(0.9)
            slider.isContinuous = true
            slider.controlSize = .small
            slider.translatesAutoresizingMaskIntoConstraints = false
            slider.widthAnchor.constraint(equalToConstant: 240).isActive = true
            slider.target = self
            slider.action = #selector(volumeSliderChanged(_:))
            volumeSlider = slider
            volumeRow.addArrangedSubview(slider)

            let volHigh = NSImageView()
            volHigh.translatesAutoresizingMaskIntoConstraints = false
            volHigh.contentTintColor = NSColor.white.withAlphaComponent(0.6)
            volHigh.image = NSImage(systemSymbolName: "speaker.wave.3.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular))
            volumeRow.addArrangedSubview(volHigh)

            self.volumeRow = volumeRow
            player.addArrangedSubview(volumeRow)
            volumeRow.isHidden = !spotifyRunning

            openSpotifyButton = PillButton(title: "Open Spotify", width: 160, height: 36) { self.openSpotify() }
            openSpotifyButton.isHidden = true
            player.addArrangedSubview(openSpotifyButton)
        } else {
            // Other displays: just the timer, centred
            let stack = column(0)
            stack.centerYAnchor.constraint(equalTo: root.centerYAnchor).isActive = true
            _ = makeCountdown(into: stack)
        }

        updateCountdown()
        return root
    }

    func makeLabel(_ text: String, size: CGFloat, color: NSColor) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: size)
        l.textColor = color
        l.alignment = .center
        return l
    }

    func applyShadow(_ label: NSTextField) {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.6)
        shadow.shadowBlurRadius = 8
        shadow.shadowOffset = .zero
        label.shadow = shadow
    }

    func makeButton(_ title: String, size: CGFloat, action: @escaping () -> Void) -> NSButton {
        let b = NSButton(title: title, target: nil, action: nil)
        b.bezelStyle = .rounded
        b.font = NSFont.systemFont(ofSize: size)
        b.contentTintColor = .white
        b.setButtonType(.momentaryPushIn)
        let handler = ButtonHandler(action: action)
        b.target = handler
        b.action = #selector(ButtonHandler.fire)
        objc_setAssociatedObject(b, "handler", handler, .OBJC_ASSOCIATION_RETAIN)
        return b
    }

    // MARK: Tick

    func tick() {
        guard let session = session else { cleanupAndExit() }
        // Setting the clock forward moves the session with it, so it can't end the lock early
        session.checkClock()
        if let secs = session.takeExtendRequest() { session.extend(by: secs) }
        endTime = session.end
        lockStartedAt = session.start
        lockStatusItem?.refresh()
        let canExtend = session.canExtend
        for b in extendButtons where b.isHidden == canExtend { b.isHidden = !canExtend }
        if Date() >= endTime {
            cleanupAndExit()
        }
        // Deleting or editing the files can't end or soften the lock; they're put back
        session.enforce()
        if let code = session.takeUnlockRequest() {
            if code == "pass" {
                useEmergencyPass()
            } else if passcodeMatches(code) {
                flLog("session: unlocked with the code from focuslock unlock")
                cleanupAndExit(outcome: .code, token: code)
            }
            flLog("session: wrong code from focuslock unlock")
        }

        pomodoro = session.pomodoro
        lockIn = session.lockIn
        var phase: (isBreak: Bool, round: Int, phaseEnd: Date)? = nil
        if let session = pomodoro {
            let p = session.phase(at: Date())
            phase = p
            if p.isBreak {
                if !inBreak { enterBreak() }
                updateSessionPanel(session: session, phase: p)
                return
            }
            if inBreak { exitBreak() }
        } else if inBreak {
            exitBreak()
        }
        if let li = lockIn {
            if !inLockIn { enterLockIn() }
            enforceLockIn(li)
            updateSessionPanel(session: pomodoro, phase: phase)
            return
        }
        if inLockIn { leaveLockIn() }

        // A full-screen app can pull the user onto a Space the lock windows are not on; recreate them there
        if let mw = mainWindow, !mw.isOnActiveSpace { buildWindows() }
        if !NSApp.isActive || mainWindow?.isKeyWindow != true {
            NSApp.activate(ignoringOtherApps: true)
            mainWindow?.makeKey()
        }
        for w in windows { w.orderFrontRegardless() }
        applyKiosk()

        updateCountdown()
    }

    // MARK: Pomodoro break / lock-in

    func makeSessionPanel() -> SessionPanel {
        if let panel = sessionPanel { return panel }
        let panel = SessionPanel(
            onSubmitCode: { [weak self] code in
                guard let self = self else { return false }
                if self.passcodeMatches(code) {
                    self.cleanupAndExit(outcome: .code, token: code)
                }
                return false
            },
            onPrevious: { [weak self] in
                self?.spotify("tell application \"Spotify\" to previous track")
            },
            onPlayPause: { [weak self] in self?.togglePlayPause() },
            onNext: { [weak self] in
                self?.spotify("tell application \"Spotify\" to next track")
            },
            onOpenSpotify: { [weak self] in self?.openSpotify() }
        )
        sessionPanel = panel
        panel.onUsePass = { [weak self] in self?.useEmergencyPass() }
        panel.passAvailable = passButtonTitle != nil
        panel.setArtwork(currentArt)
        return panel
    }

    /// When the lock started: the state file's modification date (written by the CLI at start).
    func lockStartDate() -> Date {
        if let d = lockStartedAt { return d }
        let d = session?.start ?? Date()
        lockStartedAt = d
        return d
    }

    func enterBreak() {
        fullScreenExitGeneration += 1
        fullScreenExitInProgress = false
        stopSiteTimer()
        inBreak = true
        inLockIn = false
        restoreAppsAfterLockIn()
        for w in windows { w.orderOut(nil) }
        NSApp.presentationOptions = []
        NSSound(named: "Glass")?.play()
        _ = makeSessionPanel()
        if NSApp.isActive { NSApp.deactivate() }
    }

    func exitBreak() {
        inBreak = false
        sessionPanel?.hideCodeEntry()
        NSSound(named: "Glass")?.play()
        if lockIn != nil {
            enterLockIn()
        } else {
            sessionPanel?.hide()
            buildWindows()
            applyKiosk()
            NSApp.activate(ignoringOtherApps: true)
            mainWindow?.makeKeyAndOrderFront(nil)
            if let field = passField {
                mainWindow?.makeFirstResponder(field)
            }
        }
    }

    func enterLockIn() {
        inLockIn = true
        flLog("enterLockIn apps=\(lockIn?.apps.joined(separator: ",") ?? "-") sites=\(lockIn?.domains.joined(separator: ",") ?? "-") trusted=\(FullScreenControl.isTrusted)")
        for w in windows { w.orderOut(nil) }
        NSApp.presentationOptions = []
        _ = makeSessionPanel()
        lastOpenAttempt = .distantPast
        if NSApp.isActive { NSApp.deactivate() }
        startSiteTimer()
        if let li = lockIn {
            startFullScreenExit(li)
        }
    }

    /// How other apps' full-screen windows are handled at lock start: "instant" (default), "fast" or
    /// "thorough"; see startFullScreenExit.
    static var fullScreenExitMode: String {
        let d = UserDefaults.standard
        if let m = d.string(forKey: "FullScreenExitMode")?.lowercased(),
           ["instant", "fast", "thorough"].contains(m) { return m }
        return d.bool(forKey: "ThoroughFullScreenExit") ? "thorough" : "instant"
    }

    /// Takes other full-screen windows out of full screen where macOS allows it, so there are fewer
    /// Spaces to swipe to: every app in parallel through Accessibility (works across Spaces), each
    /// app hidden as soon as its windows are out. Only "thorough" mode then visits the Space of any
    /// window still full screen.
    func startFullScreenExit(_ li: LockIn) {
        guard FullScreenControl.isTrusted else {
            flLog("fullscreen: not trusted")
            return
        }
        let me = ProcessInfo.processInfo.processIdentifier
        let allowedPIDs = Set(NSWorkspace.shared.runningApplications
            .filter { li.allowsApp($0.bundleIdentifier) }.map(\.processIdentifier))
        let targets = Array(FullScreenControl.fullScreenWindows()
            // Allowed apps keep their full-screen windows, browsers in website mode included: the
            // website check runs on whichever browser window is in front, so a full-screen browser
            // window on another Space is still held to the allowed sites. Taking those out of full
            // screen (and putting them back at every break) made the screen jump between Spaces.
            .filter { w in w.pid != me && !allowedPIDs.contains(w.pid) }
            .prefix(12))
        flLog("fullscreen windows: " + targets.map {
            "\(NSRunningApplication(processIdentifier: $0.pid)?.bundleIdentifier ?? String($0.pid))#\($0.windowID)"
        }.joined(separator: ","))
        guard !targets.isEmpty else { return }
        // "instant", the default, hides every app at once (full-screen ones included, so everything is
        // gone in a few milliseconds), then asks the hidden windows to leave full screen in the
        // background. "fast" keeps full-screen apps showing until their windows are out (up to 2.5 s)
        // without switching desktops; "thorough" also visits the desktop of any window that won't
        // leave (the old 8-21 s behaviour).
        // Set with: defaults write com.focuslock.app FullScreenExitMode instant|fast|thorough
        let mode = Self.fullScreenExitMode
        guard mode != "instant" else {
            startInstantFullScreenExit(li, targets: targets)
            return
        }

        // Hide everything that has no full-screen window right away, so only those take time
        let fullScreenPIDs = Set(targets.map(\.pid))
        fullScreenPendingPIDs = fullScreenPIDs
        hideDisallowedApps(li, running: NSWorkspace.shared.runningApplications, except: fullScreenPIDs)

        fullScreenExitInProgress = true
        fullScreenExitGeneration += 1
        let gen = fullScreenExitGeneration
        fullScreenRetried = false
        needsWindowMenu = []
        exitMethodByPID = [:]

        // Safety net: never leave the flag stuck if the sequence stalls
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                if self.fullScreenExitGeneration == gen && self.fullScreenExitInProgress {
                    flLog("fullscreen: timed out, cancelling")
                    self.fullScreenExitGeneration += 1   // stops the remaining steps
                    self.fullScreenExitInProgress = false
                }
            }
        }

        // Fast pass ("fast" mode): every app at once, without ever switching desktops. Within one app the
        // windows go one at a time, since an app animates one full-screen change at a time and drops a
        // request that arrives during another (why several Chrome windows used to stay full screen).
        // Each app is hidden the moment its first window is out, so nothing lands visibly on the
        // desktop; windows that still won't leave full screen by the deadline stay full screen on
        // their own desktop with the app hidden. The old desktop-by-desktop pass (8-20 s, the screen
        // flipping between desktops) runs only in "thorough" mode.
        let thorough = mode == "thorough"
        fullScreenVisiting = false
        let started = Date()
        let deadline = started.addingTimeInterval(thorough ? 1.6 : 2.5)
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let groups = Array(Dictionary(grouping: targets, by: \.pid))
            var elements: [UInt32: AXUIElement] = [:]
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: groups.count) { i in
                let pid = groups[i].key
                let wins = groups[i].value
                let els = FullScreenControl.windowElements(pid: pid, wanted: Set(wins.map(\.windowID)))
                lock.lock(); elements.merge(els) { a, _ in a }; lock.unlock()
                let app = NSRunningApplication(processIdentifier: pid)
                var hidden = false
                for w in wins {
                    guard let el = els[w.windowID], Date() < deadline else { continue }
                    let t = Date()
                    var how = FullScreenControl.exitAndWait(el, windowID: w.windowID, deadline: deadline)
                    if how == nil && hidden {
                        // The app may ignore requests while hidden: show it for one more try
                        app?.unhide()
                        hidden = false
                        how = FullScreenControl.exitAndWait(el, windowID: w.windowID, deadline: deadline)
                        how = how.map { $0 + "+unhidden" }
                    }
                    flLog("fullscreen: \(app?.bundleIdentifier ?? String(pid))#\(w.windowID) "
                          + "\(how ?? "still full screen") in \(Int(Date().timeIntervalSince(t) * 1000)) ms")
                    // Out of full screen, the window is back on an ordinary desktop: hide the app at once
                    if how != nil, !hidden {
                        app?.hide()
                        hidden = true
                        if let id = app?.bundleIdentifier {
                            DispatchQueue.main.async { MainActor.assumeIsolated { self?.noteHiddenByLockIn(id) } }
                        }
                    }
                }
            }
            let els = elements
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self = self else { return }
                    let still = FullScreenControl.fullScreenWindowIDs()
                    let leftover = targets.filter { still.contains($0.windowID) }
                    let exited = targets.filter { !still.contains($0.windowID) }
                    flLog("fullscreen: fast pass \(Int(Date().timeIntervalSince(started) * 1000)) ms, element found for \(els.count)/\(targets.count), out \(exited.count), still full screen \(leftover.count)")
                    for w in exited { self.recordFullScreened(w) }
                    guard self.inLockIn, gen == self.fullScreenExitGeneration else { return }
                    if thorough && !leftover.isEmpty {
                        // Windows still full screen: jump to each one's Space and exit it there
                        self.fullScreenVisiting = true
                        self.fullScreenPendingPIDs = Set(leftover.map(\.pid))
                        self.hideDisallowedApps(li, running: NSWorkspace.shared.runningApplications,
                                                except: self.fullScreenPendingPIDs)
                        self.visitFullScreenWindows(0, wins: leftover, elements: els, li: li, gen: gen)
                        return
                    }
                    // Done: hide everything still showing, full-screen leftovers included
                    self.fullScreenPendingPIDs = []
                    self.fullScreenExitInProgress = false
                    self.lastOpenAttempt = .distantPast
                    self.enforceLockIn(li)
                    flLog("fullscreen: done in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
                }
            }
        }
    }

    /// "instant" mode (default): every disallowed app is hidden at once, full-screen ones included, so
    /// the screen is clear in milliseconds. Then, in the background and without ever showing an app or
    /// switching desktops, each hidden window is asked to leave full screen so fewer desktops are left
    /// behind. A window that won't leave while hidden stays full screen on its own desktop with its
    /// app hidden; swiping there is caught by the usual enforcement.
    private func startInstantFullScreenExit(_ li: LockIn, targets: [FullScreenControl.FSWindow]) {
        let started = Date()
        fullScreenPendingPIDs = []
        fullScreenExitInProgress = false
        hideDisallowedApps(li, running: NSWorkspace.shared.runningApplications)
        flLog("fullscreen: instant, everything hidden in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        let gen = fullScreenExitGeneration
        let deadline = started.addingTimeInterval(3)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let groups = Array(Dictionary(grouping: targets, by: \.pid))
            DispatchQueue.concurrentPerform(iterations: groups.count) { i in
                let pid = groups[i].key
                let wins = groups[i].value
                let els = FullScreenControl.windowElements(pid: pid, wanted: Set(wins.map(\.windowID)))
                let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? String(pid)
                // One window at a time per app: an app drops a request that arrives mid-animation
                for w in wins {
                    guard let el = els[w.windowID], Date() < deadline else { continue }
                    let t = Date()
                    let how = FullScreenControl.exitAndWait(el, windowID: w.windowID, deadline: deadline)
                    flLog("fullscreen: hidden \(id)#\(w.windowID) \(how ?? "still full screen") in \(Int(Date().timeIntervalSince(t) * 1000)) ms")
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self = self, self.inLockIn, gen == self.fullScreenExitGeneration else { return }
                    let still = FullScreenControl.fullScreenWindowIDs()
                    let exited = targets.filter { !still.contains($0.windowID) }
                    for w in exited { self.recordFullScreened(w) }
                    // Anything that showed itself while leaving full screen is hidden again here
                    self.enforceLockIn(li)
                    flLog("fullscreen: instant background pass \(Int(Date().timeIntervalSince(started) * 1000)) ms, out \(exited.count)/\(targets.count)")
                }
            }
        }
    }

    /// Polls `condition` every 0.1 s on the main queue until it holds or `timeout` passes, then calls
    /// `then` with the result. Does nothing (and clears the in-progress flag) if the lock ended or a
    /// newer full-screen pass started.
    private func waitUntil(_ condition: @escaping () -> Bool, timeout: TimeInterval, gen: Int,
                           then: @escaping (Bool) -> Void) {
        poll(condition, deadline: Date().addingTimeInterval(timeout), gen: gen, then: then)
    }

    private func poll(_ condition: @escaping () -> Bool, deadline: Date, gen: Int,
                      then: @escaping (Bool) -> Void) {
        guard inLockIn, gen == fullScreenExitGeneration else {
            fullScreenExitInProgress = false
            return
        }
        if condition() {
            then(true)
        } else if Date() >= deadline {
            then(false)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                MainActor.assumeIsolated { self?.poll(condition, deadline: deadline, gen: gen, then: then) }
            }
        }
    }

    /// Visits each still-full-screen window in turn: brings it to the front (landing on its Space),
    /// waits for the Space switch to finish, then takes it out of full screen. Finishes by resuming
    /// enforcement.
    private func visitFullScreenWindows(_ index: Int, wins: [FullScreenControl.FSWindow],
                                        elements: [UInt32: AXUIElement], li: LockIn, gen: Int) {
        guard inLockIn, gen == fullScreenExitGeneration else {
            fullScreenExitInProgress = false
            return
        }
        guard index < wins.count else {
            // One more pass for windows that didn't switch or exit the first time (timing is flaky
            // right after another window's animation)
            let still = Set(FullScreenControl.fullScreenWindows().map(\.windowID))
            let retry = wins.filter { still.contains($0.windowID) }
            if !retry.isEmpty && !fullScreenRetried {
                fullScreenRetried = true
                flLog("fullscreen: retrying \(retry.count)")
                visitFullScreenWindows(0, wins: retry, elements: elements, li: li, gen: gen)
                return
            }
            fullScreenExitInProgress = false
            lastOpenAttempt = .distantPast
            // The last window visited leaves the screen on its desktop, with the focus app active
            // but its full-screen window elsewhere. Activating an app that's already in front doesn't
            // switch desktops, so take the front briefly, then bring the focus app's full-screen
            // window forward the same way the visit pass reaches each window (SkyLight focus, then
            // the app's Window menu), which does switch desktops.
            guard let target = focusApp(li) else {
                if NSApp.isActive { NSApp.deactivate() }
                enforceLockIn(li)
                return
            }
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self = self, self.inLockIn, gen == self.fullScreenExitGeneration else { return }
                    self.returnToFocusWindow(target)
                }
            }
            enforceLockIn(li)
            return
        }
        let w = wins[index]
        // Apps with no window left to visit can be hidden straight away
        let remaining = Set(wins[index...].map(\.pid))
        if remaining != fullScreenPendingPIDs {
            fullScreenPendingPIDs = remaining
            hideDisallowedApps(li, running: NSWorkspace.shared.runningApplications, except: remaining)
        }
        guard let app = NSRunningApplication(processIdentifier: w.pid), !app.isTerminated else {
            visitFullScreenWindows(index + 1, wins: wins, elements: elements, li: li, gen: gen)
            return
        }
        app.unhide()
        // An app that needed its Window menu for one window will need it for the next one too
        let useMenuFirst = needsWindowMenu.contains(w.pid)
        let focused: Bool
        if useMenuFirst, let el = elements[w.windowID],
           FullScreenControl.focusViaWindowMenu(pid: w.pid, window: el)
            || FullScreenControl.focusViaWindowMenuCycling(pid: w.pid, spaceID: w.spaceID) {
            focused = true
        } else {
            focused = FullScreenControl.focusWindow(pid: w.pid, windowID: w.windowID,
                                                    element: elements[w.windowID])
        }

        // Wait for the Space switch to land, then a little longer for the animation to settle
        let switched: () -> Bool = w.spaceID == 0
            ? { false }
            : { FullScreenControl.activeSpaceID() == w.spaceID }
        let switchTimeout: TimeInterval = w.spaceID == 0 ? 0.8 : (useMenuFirst ? 1.5 : 0.8)
        waitUntil(switched, timeout: switchTimeout, gen: gen) { [weak self] landedFirst in
            guard let self = self, self.inLockIn, gen == self.fullScreenExitGeneration else { return }
            if !landedFirst && w.spaceID != 0 {
                // Didn't land on the window's Space: ask once more, now that earlier animations are done
                // Didn't switch: pick the window from the app's Window menu instead
                if let el = elements[w.windowID],
                   FullScreenControl.focusViaWindowMenu(pid: w.pid, window: el)
                    || FullScreenControl.focusViaWindowMenuCycling(pid: w.pid, spaceID: w.spaceID) {
                    self.needsWindowMenu.insert(w.pid)
                    flLog("fullscreen: switching via Window menu for #\(w.windowID)")
                } else {
                    _ = FullScreenControl.focusWindow(pid: w.pid, windowID: w.windowID, element: elements[w.windowID])
                    app.activate()
                }
                self.waitUntil(switched, timeout: 1.5, gen: gen) { [weak self] landed in
                    guard let self = self, self.inLockIn, gen == self.fullScreenExitGeneration else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self = self, self.inLockIn, gen == self.fullScreenExitGeneration else { return }
                            self.tryExitFullScreen(w, app: app, focused: focused, switched: landed,
                                                   li: li, gen: gen, index: index, wins: wins, elements: elements)
                        }
                    }
                }
                return
            }
            let landed = landedFirst
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self = self, self.inLockIn, gen == self.fullScreenExitGeneration else { return }
                    self.tryExitFullScreen(w, app: app, focused: focused, switched: landed,
                                           li: li, gen: gen, index: index, wins: wins, elements: elements)
                }
            }
        }
    }

    /// Shows the focus app's full-screen window (switching to its desktop), after the exit pass.
    private func returnToFocusWindow(_ bundleID: String) {
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID })
        else { return }
        let pid = app.processIdentifier
        guard let fw = FullScreenControl.fullScreenWindows().first(where: { $0.pid == pid }) else {
            // No full-screen window: an ordinary window is on this desktop already
            app.activate(options: [.activateAllWindows])
            flLog("fullscreen: done, \(bundleID) has no full-screen window, activated")
            return
        }
        let wid = fw.windowID
        let el = FullScreenControl.windowElementsFast(pid: pid, wanted: [wid])[wid]
        _ = FullScreenControl.focusWindow(pid: pid, windowID: wid, element: el)
        var shown = blockUntil(0.8) { FullScreenControl.isWindowOnScreen(wid) }
        var how = "focus"
        if !shown, let el = el {
            how = "menu"
            if FullScreenControl.focusViaWindowMenu(pid: pid, window: el) {
                shown = blockUntil(1.5) { FullScreenControl.isWindowOnScreen(wid) }
            }
        }
        if !shown, FullScreenControl.focusViaWindowMenuCycling(pid: pid, spaceID: fw.spaceID) {
            how = "menu-cycle"
            shown = blockUntil(1.5) { FullScreenControl.isWindowOnScreen(wid) }
        }
        flLog("fullscreen: done, return to \(bundleID)#\(wid) shown=\(shown) via=\(how)")
    }

    /// Tries the exit methods in order (Accessibility, menu item, keyboard shortcut), stopping at the
    /// first that takes the window out of full screen, then moves on to the next window.
    private func tryExitFullScreen(_ w: FullScreenControl.FSWindow, app: NSRunningApplication,
                                   focused: Bool, switched: Bool, li: LockIn, gen: Int, index: Int,
                                   wins: [FullScreenControl.FSWindow], elements: [UInt32: AXUIElement]) {
        let exited: () -> Bool = { !FullScreenControl.isWindowFullScreen(w.windowID) }
        var methods: [String] = ["ax", "menu", "keys"]
        if let worked = exitMethodByPID[w.pid], let i = methods.firstIndex(of: worked) {
            methods.remove(at: i)
            methods.insert(worked, at: 0)
        }
        func attempt(_ i: Int) {
            guard inLockIn, gen == fullScreenExitGeneration else {
                fullScreenExitInProgress = false
                return
            }
            guard i < methods.count else {
                flLog("fullscreen visit \(app.bundleIdentifier ?? String(w.pid))#\(w.windowID) focused=\(focused) switched=\(switched) method=none")
                visitFullScreenWindows(index + 1, wins: wins, elements: elements, li: li, gen: gen)
                return
            }
            let method = methods[i]
            var sent = false
            switch method {
            case "ax":
                // Re-fetch: the element captured before the Space switch can be stale
                if let el = FullScreenControl.windowElements(pid: w.pid, wanted: [w.windowID])[w.windowID] {
                    sent = FullScreenControl.setFullScreen(el, false)
                }
            case "menu":
                // Only when the target is the app's focused window, or the menu would toggle another one
                if FullScreenControl.focusedWindowIs(pid: w.pid, windowID: w.windowID) {
                    sent = FullScreenControl.exitViaMenu(pid: w.pid)
                }
            case "keys":
                // Never send the shortcut to another app or another window
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == w.pid,
                   FullScreenControl.focusedWindowIs(pid: w.pid, windowID: w.windowID) {
                    FullScreenControl.sendToggleFullScreenShortcut()
                    sent = true
                }
            default:
                break
            }
            guard sent else {
                attempt(i + 1)
                return
            }
            // An exit that's going to happen starts within a moment; the poll returns as soon as it's done
            waitUntil(exited, timeout: 1.0, gen: gen) { [weak self] ok in
                guard let self = self, self.inLockIn, gen == self.fullScreenExitGeneration else { return }
                if ok {
                    self.exitMethodByPID[w.pid] = method
                    flLog("fullscreen visit \(app.bundleIdentifier ?? String(w.pid))#\(w.windowID) focused=\(focused) switched=\(switched) method=\(method)")
                    self.recordFullScreened(w, slow: true)
                    self.visitFullScreenWindows(index + 1, wins: wins, elements: elements, li: li, gen: gen)
                } else {
                    attempt(i + 1)
                }
            }
        }
        attempt(0)
    }

    /// `slow`: the window ignored the background request and had to be brought to the front to leave
    /// full screen. Such windows usually need the same at restore, so they are restored first.
    private func recordFullScreened(_ w: FullScreenControl.FSWindow, slow: Bool = false) {
        guard let id = NSRunningApplication(processIdentifier: w.pid)?.bundleIdentifier else { return }
        let entry = "\(id) \(w.windowID)"
        // Keep the slow mark if an earlier lock-in pass (before a break) recorded it
        if slow || fullScreenedByLockIn.contains(entry + " slow") {
            fullScreenedByLockIn.remove(entry)
            fullScreenedByLockIn.insert(entry + " slow")
        } else {
            fullScreenedByLockIn.insert(entry)
        }
        saveFullScreened()
    }

    func saveFullScreened() {
        try? fullScreenedByLockIn.sorted().joined(separator: "\n")
            .write(to: fullScreenAppsFile, atomically: true, encoding: .utf8)
    }

    /// Blocking poll every 50 ms (used while restoring, when nothing else needs the main thread)
    private func blockUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            usleep(50_000)
        }
        return condition()
    }

    func restoreAppsAfterLockIn() {
        guard !hiddenByLockIn.isEmpty || !fullScreenedByLockIn.isEmpty else { return }
        // isHidden isn't always accurate (full-screen apps), and unhiding a visible app does nothing
        for app in NSWorkspace.shared.runningApplications
        where hiddenByLockIn.contains(app.bundleIdentifier ?? "") {
            app.unhide()
        }
        hiddenByLockIn.removeAll()
        try? FileManager.default.removeItem(at: hiddenAppsFile)

        if !fullScreenedByLockIn.isEmpty {
            usleep(400_000)   // let the unhidden apps become visible before going full screen
            var wanted: [String: Set<UInt32>] = [:]
            var slowWindows: Set<UInt32> = []
            for entry in fullScreenedByLockIn {
                let parts = entry.split(separator: " ")
                guard let first = parts.first else { continue }
                let wid = parts.count > 1 ? UInt32(parts[1]) : nil
                wanted[String(first), default: []].formUnion(wid.map { [$0] } ?? [])
                if let wid = wid, parts.count > 2, parts[2] == "slow" { slowWindows.insert(wid) }
            }
            // Find every window and read its title first, while they're all on this desktop: once a
            // window goes full screen onto its own desktop, the others' titles can't be read any more
            var plan: [(app: NSRunningApplication, id: String, elements: [UInt32: AXUIElement])] = []
            var titles: [UInt32: String] = [:]
            for app in NSWorkspace.shared.runningApplications {
                guard let id = app.bundleIdentifier, let wids = wanted[id] else { continue }
                if wids.isEmpty {
                    FullScreenControl.enterFullScreen(pid: app.processIdentifier)
                    continue
                }
                let elements = FullScreenControl.windowElementsFast(pid: app.processIdentifier, wanted: wids)
                for (wid, el) in elements {
                    var v: CFTypeRef?
                    if AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &v) == .success,
                       let t = v as? String, !t.isEmpty { titles[wid] = t }
                }
                plan.append((app, id, elements))
            }
            // Restore order matters. Once a window goes full screen, the screen moves to its desktop,
            // and a window that has to be brought to the front first (Chrome usually does, for one of
            // its windows) can then no longer be reached and stays a normal window. So the windows
            // that needed that at lock start go first, while everything is still on this desktop.
            var queue: [(app: NSRunningApplication, id: String, wid: UInt32, el: AXUIElement)] = []
            for (app, id, elements) in plan {
                for (wid, el) in elements.sorted(by: { $0.key < $1.key }) { queue.append((app, id, wid, el)) }
            }
            queue = queue.filter { slowWindows.contains($0.wid) } + queue.filter { !slowWindows.contains($0.wid) }
            for (app, id, wid, el) in queue {
                let pid = app.processIdentifier
                // The window server's answer; AXFullScreen on a remote element can lag or stay stale
                let isFull = { FullScreenControl.isWindowFullScreen(wid) || FullScreenControl.isFullScreen(el) }
                if isFull() { continue }
                let t0 = Date()
                FullScreenControl.setFullScreen(el, true)
                var ok = blockUntil(0.6, isFull)
                var method = "ax"
                if !ok {
                    // Background apps often ignore it (Preview, Qt apps, windows on another desktop):
                    // bring that window to the front first, then try AX, the app's menu, then the keys
                    // In front, focused, and its desktop done switching in (requests sent mid-switch get lost)
                    let inFront = {
                        FullScreenControl.isFrontmost(pid: pid)
                            && FullScreenControl.focusedWindowIs(pid: pid, windowID: wid)
                            && FullScreenControl.isWindowOnScreen(wid)
                    }
                    _ = FullScreenControl.focusWindow(pid: pid, windowID: wid, element: el)
                    var focused = blockUntil(0.8, inFront)
                    // SkyLight doesn't switch desktops for some apps (Preview); choosing the window from
                    // its Window menu does, and then SkyLight can bring the app forward
                    if !focused {
                        let pressed = titles[wid].map { FullScreenControl.focusViaWindowMenu(pid: pid, title: $0) }
                            ?? FullScreenControl.focusViaWindowMenu(pid: pid, window: el)
                        // Leaving another full-screen desktop takes a moment; keep asking until it's in front
                        for _ in 0..<(pressed ? 5 : 0) {
                            usleep(250_000)
                            _ = FullScreenControl.focusWindow(pid: pid, windowID: wid, element: el)
                            if blockUntil(0.35, inFront) { focused = true; break }
                        }
                        if !focused { flLog("restore: window menu pressed=\(pressed), still not in front") }
                    }
                    // The title didn't match a Window menu entry (or the switch didn't take): choose the
                    // app's other windows from that menu in turn until this one is in front. Leaving a
                    // full-screen desktop takes a moment, so each choice gets a little longer.
                    if !focused {
                        focused = FullScreenControl.focusViaWindowMenuCycling(pid: pid, wait: 1.5) {
                            _ = FullScreenControl.focusWindow(pid: pid, windowID: wid, element: el)
                            return inFront()
                        }
                        flLog("restore: window menu cycling, in front=\(focused)")
                    }
                    // After an earlier window went full screen, this one is on a desktop that isn't
                    // showing. Activating the app makes macOS switch to the desktop with its windows,
                    // which focusing one window doesn't always do (Safari, TextEdit, Preview)
                    if !focused {
                        app.activate(options: [.activateAllWindows])
                        for _ in 0..<6 {
                            usleep(250_000)
                            _ = FullScreenControl.focusWindow(pid: pid, windowID: wid, element: el)
                            if blockUntil(0.35, inFront) { focused = true; break }
                        }
                        flLog("restore: activate app, in front=\(focused)")
                    }
                    if focused {
                        usleep(250_000)   // let the switch animation finish
                        method = "focus+ax"
                        FullScreenControl.setFullScreen(el, true)
                        ok = blockUntil(0.6, isFull)
                        var usedMenu = false
                        if !ok, FullScreenControl.exitViaMenu(pid: pid, enter: true) {
                            method = "focus+menu"
                            usedMenu = true
                            ok = blockUntil(2.0, isFull)
                        }
                        // The shortcut toggles, so only when there was no menu item: after a menu press
                        // that is still animating it would undo it. The keys go to whatever is in front.
                        if !ok, !usedMenu, inFront() {
                            method = "focus+keys"
                            FullScreenControl.sendToggleFullScreenShortcut()
                            ok = blockUntil(1.0, isFull)
                        }
                    } else {
                        // Not confirmed in front, but the app may still take the request
                        method = "nofocus+ax"
                        FullScreenControl.setFullScreen(el, true)
                        ok = blockUntil(1.0, isFull)
                    }
                }
                flLog("restore fullscreen \(id)#\(wid) ok=\(ok) method=\(method) "
                      + String(format: "%.1fs", Date().timeIntervalSince(t0)))
                if ok { usleep(500_000) }   // let the animation finish before the next window
            }
            fullScreenedByLockIn.removeAll()
            try? FileManager.default.removeItem(at: fullScreenAppsFile)
            // Going back into full screen switches Spaces; end up in the app they were focusing in
            if let li = lockIn, let target = focusApp(li) {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                proc.arguments = ["-b", target]
                try? proc.run()
            }
        }
    }

    func leaveLockIn() {
        fullScreenExitGeneration += 1
        fullScreenExitInProgress = false
        stopSiteTimer()
        inLockIn = false
        restoreAppsAfterLockIn()
        sessionPanel?.hide()
        buildWindows()
        applyKiosk()
        NSApp.activate(ignoringOtherApps: true)
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    /// Hides every regular app that isn't allowed (and isn't in `except`), plus anything still
    /// showing a window. Saves the list once at the end so the apps come back later.
    func hideDisallowedApps(_ li: LockIn, running: [NSRunningApplication], except: Set<pid_t> = []) {
        let me = ProcessInfo.processInfo.processIdentifier
        // An app can report itself hidden while a window still shows (seen with Preview right after
        // leaving full screen), so anything with a visible window gets hidden again too.
        let onScreenPIDs = Set((CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                          kCGNullWindowID) as? [[String: Any]] ?? [])
            .filter { ($0[kCGWindowLayer as String] as? Int) == 0 }
            .compactMap { $0[kCGWindowOwnerPID as String] as? pid_t })
        var changed = false
        for app in running {
            if app.activationPolicy == .regular,
               app.processIdentifier != me,
               !except.contains(app.processIdentifier),
               !li.allowsApp(app.bundleIdentifier),
               !app.isHidden || onScreenPIDs.contains(app.processIdentifier) {
                app.hide()
                if let id = app.bundleIdentifier, !hiddenByLockIn.contains(id) {
                    hiddenByLockIn.insert(id)
                    changed = true
                    // hide() often returns false even though the app does hide a moment later,
                    // so log whether it actually ended up hidden instead
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        flLog("hide \(id) -> \(app.isHidden ? "hidden" : "still visible")")
                    }
                }
            }
        }
        if changed {
            try? hiddenByLockIn.sorted().joined(separator: "\n")
                .write(to: hiddenAppsFile, atomically: true, encoding: .utf8)
        }
    }

    /// Remembers an app hidden outside hideDisallowedApps, so it comes back when the lock ends.
    func noteHiddenByLockIn(_ id: String) {
        guard !hiddenByLockIn.contains(id) else { return }
        hiddenByLockIn.insert(id)
        try? hiddenByLockIn.sorted().joined(separator: "\n")
            .write(to: hiddenAppsFile, atomically: true, encoding: .utf8)
    }

    func enforceLockIn(_ li: LockIn) {
        let running = NSWorkspace.shared.runningApplications
        if fullScreenExitInProgress && fullScreenVisiting {
            // Leave the apps still being taken out of full screen alone (and don't change the front
            // app mid-switch), but keep everything else hidden, including apps opened meanwhile
            hideDisallowedApps(li, running: running, except: fullScreenPendingPIDs)
            return
        }
        // The fast pass never switches desktops, so the focus app can come forward meanwhile; only
        // the apps it is still working on are left for it to hide
        let pending: Set<pid_t> = fullScreenExitInProgress ? fullScreenPendingPIDs : []
        let me = ProcessInfo.processInfo.processIdentifier
        if li.blockMode {
            enforceBlockList(li, running: running, me: me, except: pending)
            return
        }
        let allowedApps = running.filter {
            li.allowsApp($0.bundleIdentifier) && !$0.isTerminated
        }
        let allowed = allowedApps.first
        if let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
           li.allowsApp(front) {
            lastAllowedApp = front
        }
        hideDisallowedApps(li, running: running, except: pending)
        for app in allowedApps where app.isHidden {
            app.unhide()
        }
        let front = NSWorkspace.shared.frontmostApplication
        let frontIsAllowed = li.allowsApp(front?.bundleIdentifier)
        // Logged on change only; this runs every second
        let state = frontIsAllowed ? "" : "front=\(front?.bundleIdentifier ?? "-") allowedRunning=\(allowed != nil)"
        if state != lastEnforceLog {
            if !state.isEmpty { flLog(state) }
            lastEnforceLog = state
        }
        let frontIsMe = front?.processIdentifier == me
        // Menu bar apps aren't .regular, so the loop above skips them. Hide one when it takes the
        // front; Apple's own background UI (password prompts, Control Center, Force Quit) stays usable.
        if let front = front, !frontIsAllowed, !frontIsMe, front.activationPolicy != .regular,
           let id = front.bundleIdentifier, !id.hasPrefix("com.apple.") {
            _ = front.hide()
            if !hiddenByLockIn.contains(id) {
                hiddenByLockIn.insert(id)
                try? hiddenByLockIn.sorted().joined(separator: "\n")
                    .write(to: hiddenAppsFile, atomically: true, encoding: .utf8)
            }
        }
        if allowed == nil || (!frontIsAllowed && !frontIsMe) {
            if Date().timeIntervalSince(lastOpenAttempt) > 1.5 {
                lastOpenAttempt = Date()
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                proc.arguments = ["-b", focusApp(li) ?? li.apps[0]]
                try? proc.run()
                noteBlockedAttempt(front?.bundleIdentifier)
            }
        }
    }

    /// Block mode: every app stays usable except the blocked ones, which are hidden whenever they
    /// show up. Nothing is opened in their place, and apps the user hid themselves stay hidden.
    func enforceBlockList(_ li: LockIn, running: [NSRunningApplication], me: pid_t, except: Set<pid_t> = []) {
        let front = NSWorkspace.shared.frontmostApplication
        if let id = front?.bundleIdentifier, li.allowsApp(id), front?.processIdentifier != me {
            lastAllowedApp = id
        }
        let frontBlocked = front.map { $0.processIdentifier != me && !li.allowsApp($0.bundleIdentifier) } ?? false
        hideDisallowedApps(li, running: running, except: except)
        if let front = front, frontBlocked {
            if front.activationPolicy != .regular, let id = front.bundleIdentifier, !id.hasPrefix("com.apple.") {
                _ = front.hide()
            }
            noteBlockedAttempt(front.bundleIdentifier)
            // Hand the front to the last allowed app, so the blocked one doesn't keep it
            if let last = lastAllowedApp,
               let app = running.first(where: { $0.bundleIdentifier == last && !$0.isTerminated }) {
                app.activate()
            }
        }
    }

    /// Counts a blocked app or site showing up, once per thing per 10 seconds, for history.
    func noteBlockedAttempt(_ what: String?) {
        guard let what = what else { return }
        let now = Date()
        if let last = lastAttemptAt[what], now.timeIntervalSince(last) < 10 { return }
        lastAttemptAt[what] = now
        blockedAttempts += 1
        UserDefaults.standard.set(blockedAttempts, forKey: "sessionAttempts")
    }

    // MARK: Website lock

    /// Starts the fast website check. Runs independently of the full-screen exit so other tabs
    /// can't stay usable while that's in progress.
    func startSiteTimer() {
        stopSiteTimer()
        let t = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.siteTick() }
        }
        siteTimer = t
    }

    func stopSiteTimer() {
        siteTimer?.invalidate()
        siteTimer = nil
    }

    func siteTick() {
        guard inLockIn, let li = lockIn, li.checksSites,
              let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              li.restrictsSites(front),
              let browser = SupportedBrowser.find(front),
              !siteCheckInFlight else { return }
        checkSite(li, browser)
    }

    /// Never changes an existing tab's URL. If the front window's visible tab isn't allowed, switches
    /// to an allowed tab (in the front window if possible, else another window brought to the front),
    /// or opens a single new tab on the allowed domain when there is no allowed tab anywhere.
    func checkSite(_ li: LockIn, _ browser: SupportedBrowser) {
        guard li.checksSites else { return }
        siteCheckInFlight = true
        let bid = browser.bundleID
        // Cheap check first (runs every 0.4 s while the browser is in front): only the front
        // window's visible tab. Listing every tab of every window each time made big browser
        // sessions lag, so that only happens when the visible tab isn't allowed.
        let quickScript = """
        if application id "\(bid)" is running then
          tell application id "\(bid)"
            if (count of windows) is 0 then return "OK"
            try
              return "OK" & linefeed & (URL of \(browser.tabProperty) of window 1)
            end try
            return "OK" & linefeed & "-"
          end tell
        end if
        return "OK"
        """
        ScriptRunner.site.run(quickScript) { [weak self] result in
            guard let self = self else { return }
            guard self.inLockIn, self.lockIn == li,
                  let result = result, result.hasPrefix("OK") else {
                // The script failed or timed out: try again next tick rather than act on no data
                self.siteCheckInFlight = false
                return
            }
            let url = result.split(whereSeparator: \.isNewline).dropFirst().first.map(String.init)
            if let url = url, li.allows(urlString: url) {
                self.siteCheckInFlight = false
                return
            }
            self.checkAllTabs(li, browser, blockedURL: url)
        }
    }

    /// Lists every tab, then switches to an allowed one or opens one (see checkSite). Never changes
    /// a tab's address, so unsaved work on a blocked page is still there after the lock. In block
    /// mode the tab opened when there's nowhere else to go is FocusLock's "Stay focused" page.
    private func checkAllTabs(_ li: LockIn, _ browser: SupportedBrowser, blockedURL: String? = nil) {
        let domains = li.domains
        let bid = browser.bundleID
        let isSafari = browser.tabProperty == "current tab"
        let visibleIndexExpr = isSafari
            ? "index of current tab of w"
            : "active tab index of w"
        let script = """
        if application id "\(bid)" is running then
          tell application id "\(bid)"
            set out to "OK" & linefeed
            set i to 0
            repeat with w in windows
              set i to i + 1
              try
                set vis to \(visibleIndexExpr)
                set urls to URL of tabs of w
                repeat with j from 1 to count of urls
                  set flag to "0"
                  if j is vis then set flag to "1"
                  set out to out & (i as text) & (character id 9) & (j as text) & (character id 9) & flag & (character id 9) & (item j of urls) & linefeed
                end repeat
              end try
            end repeat
            return out
          end tell
        end if
        return "OK"
        """
        ScriptRunner.site.run(script) { [weak self] output in
            guard let self = self else { return }
            guard self.inLockIn, self.lockIn == li else {
                self.siteCheckInFlight = false
                return
            }
            // A failed or timed-out script says nothing about the tabs. Acting on it as "no allowed
            // tab" opened a new tab on the allowed site every few seconds.
            guard let result = output, result.hasPrefix("OK") else {
                flLog("site: tab list failed")
                self.siteCheckInFlight = false
                return
            }
            // Parse "i<TAB>j<TAB>A<TAB>url" lines
            var tabs: [(window: Int, tab: Int, visible: Bool, url: String)] = []
            for line in result.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
                guard parts.count == 4,
                      let i = Int(parts[0]), let j = Int(parts[1]) else { continue }
                tabs.append((i, j, parts[2] == "1", String(parts[3])))
            }

            // Front window's visible tab already allowed: remember it and do nothing.
            if let front = tabs.first(where: { $0.window == 1 && $0.visible }),
               li.allows(urlString: front.url) {
                self.lastAllowedTab = (1, front.tab, front.url)
                self.siteCheckInFlight = false
                return
            }

            // Pick a target: a tab in window 1 first (preferring the last allowed URL), else any window.
            let window1 = tabs.filter { $0.window == 1 && li.allows(urlString: $0.url) }
            var target: (window: Int, tab: Int, visible: Bool, url: String)?
            if let last = self.lastAllowedTab, last.window == 1,
               let match = window1.first(where: { $0.url == last.url }) {
                target = match
            } else if let first = window1.first {
                target = first
            } else if let other = tabs.first(where: { $0.window > 1 && li.allows(urlString: $0.url) }) {
                target = other
            }

            if let target = target {
                self.lastAllowedTab = (target.window, target.tab, target.url)
                let switchScript: String
                if isSafari {
                    switchScript = """
                    tell application id "\(bid)"
                      set current tab of window \(target.window) to tab \(target.tab) of window \(target.window)
                      \(target.window > 1 ? "set index of window \(target.window) to 1" : "")
                    end tell
                    """
                } else {
                    switchScript = """
                    tell application id "\(bid)"
                      set active tab index of window \(target.window) to \(target.tab)
                      \(target.window > 1 ? "set index of window \(target.window) to 1" : "")
                    end tell
                    """
                }
                flLog("site: switched to window \(target.window) tab \(target.tab)")
                self.noteBlockedAttempt("site")
                ScriptRunner.site.run(switchScript) { [weak self] _ in
                    self?.siteCheckInFlight = false
                }
                return
            }

            // No allowed tab anywhere: open one new tab, rate-limited so a slow load can't spawn duplicates.
            guard Date().timeIntervalSince(self.lastNewTabAt) >= 5 else {
                self.siteCheckInFlight = false
                return
            }
            self.lastNewTabAt = Date()
            let newURL = li.blockMode
                ? BlockedPage.url(site: blockedURL.flatMap { URL(string: $0)?.host } ?? "", until: self.endTime)
                : "https://" + domains[0]
            let openScript: String
            if isSafari {
                openScript = """
                tell application id "\(bid)"
                  if (count of windows) is 0 then
                    make new document with properties {URL:"\(newURL)"}
                  else
                    tell window 1 to set current tab to (make new tab with properties {URL:"\(newURL)"})
                  end if
                end tell
                """
            } else {
                openScript = """
                tell application id "\(bid)"
                  if (count of windows) is 0 then
                    make new window
                    set URL of active tab of window 1 to "\(newURL)"
                  else
                    make new tab at end of tabs of window 1 with properties {URL:"\(newURL)"}
                  end if
                end tell
                """
            }
            flLog("site: opened new tab")
            self.noteBlockedAttempt("site")
            ScriptRunner.site.run(openScript) { [weak self] _ in
                self?.siteCheckInFlight = false
            }
        }
    }

    func updateSessionPanel(session: Pomodoro?, phase: (isBreak: Bool, round: Int, phaseEnd: Date)?) {
        func clock(_ seconds: Int) -> String {
            seconds >= 3600
                ? String(format: "%d:%02d:%02d", seconds / 3600, (seconds % 3600) / 60, seconds % 60)
                : String(format: "%d:%02d", seconds / 60, seconds % 60)
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm a"
        // "Notes and Chrome · desmos.com" (or "" for a whole-screen lock)
        var place = allowedAppDisplayName()
        if let li = lockIn, li.blockMode {
            place = BlockedPage.describe(li)
        } else if let domains = lockIn?.domains, !domains.isEmpty {
            place += (place.isEmpty ? "" : " · ") + domains.joined(separator: ", ")
        }
        func withPlace(_ tail: String) -> String { place.isEmpty ? tail : "\(place) · \(tail)" }

        guard let session = session, let phase = phase else {
            // Plain lock (start / until): count down to the end time.
            let remaining = max(0, Int(endTime.timeIntervalSinceNow.rounded(.up)))
            let start = lockStartDate()
            let total = endTime.timeIntervalSince(start)
            let progress = total > 0 ? Date().timeIntervalSince(start) / total : 0
            makeSessionPanel().update(time: clock(remaining), label: "Focus",
                                      detail: withPlace("until " + formatter.string(from: endTime)),
                                      progress: progress, isBreak: false, unlockTitle: "Unlock…")
            return
        }
        let remaining = max(0, Int(phase.phaseEnd.timeIntervalSinceNow.rounded(.up)))
        let phaseLength = phase.isBreak ? session.brk : session.focus
        let progress = phaseLength > 0 ? (phaseLength - Double(remaining)) / phaseLength : 0
        if phase.isBreak {
            let next = min(phase.round + 1, session.rounds)
            let detail = lockIn != nil && !place.isEmpty && lockIn?.blockMode != true
                ? "Back to \(place) for round \(next)"
                : "Locks again for round \(next) of \(session.rounds)"
            makeSessionPanel().update(time: clock(remaining),
                                      label: "Break · round \(phase.round) of \(session.rounds)",
                                      detail: detail, progress: progress, isBreak: true,
                                      unlockTitle: "End session…")
        } else {
            makeSessionPanel().update(time: clock(remaining),
                                      label: "Focus · round \(phase.round) of \(session.rounds)",
                                      detail: withPlace((phase.round >= session.rounds ? "ends " : "break at ")
                                                        + formatter.string(from: phase.phaseEnd)),
                                      progress: progress, isBreak: false, unlockTitle: "Unlock…")
        }
    }

    func allowedAppDisplayName() -> String {
        guard let li = lockIn else { return "" }
        if allowedAppBundleID != li.apps.joined(separator: ",") {
            allowedAppBundleID = li.apps.joined(separator: ",")
            allowedAppName = nil
        }
        if let cached = allowedAppName { return cached }
        let names = li.apps.map { bundleID -> String in
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                let display = FileManager.default.displayName(atPath: url.path)
                return display.hasSuffix(".app") ? String(display.dropLast(4)) : display
            }
            return bundleID
        }
        let name: String
        switch names.count {
        case 0: name = ""
        case 1: name = names[0]
        case 2: name = "\(names[0]) and \(names[1])"
        default: name = names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
        allowedAppName = name
        return name
    }

    func toggleClock() {
        showClock.toggle()
        UserDefaults.standard.set(showClock, forKey: "showClock")
        updateCountdown()
    }

    func updateCountdown() {
        // With a pomodoro session the countdown targets the current focus phase's end.
        var target = endTime
        var phaseEnd: Date? = nil
        if let session = pomodoro {
            let phase = session.phase(at: Date())
            if !phase.isBreak {
                target = phase.phaseEnd
                phaseEnd = phase.phaseEnd
            }
        }

        let timeFormatter = DateFormatter()
        timeFormatter.dateFormat = "h:mm a"
        for label in focusTitleLabels {
            if let session = pomodoro {
                let phase = session.phase(at: Date())
                if phase.isBreak {
                    // Break isn't shown on this screen; keep the last focus text.
                    continue
                }
                let round = min(max(phase.round, 1), session.rounds)
                label.stringValue = "Round \(round) of \(session.rounds) · "
                    + (round >= session.rounds ? "ends " : "break at ")
                    + timeFormatter.string(from: phase.phaseEnd)
            } else {
                label.stringValue = "Focus · ends " + timeFormatter.string(from: endTime)
            }
        }

        // Progress bar
        let progress: CGFloat
        if let session = pomodoro {
            let phase = session.phase(at: Date())
            if phase.isBreak {
                progress = 0
            } else {
                let total = session.focus
                let elapsed = total - max(0, phase.phaseEnd.timeIntervalSinceNow)
                progress = total > 0 ? CGFloat(elapsed / total) : 0
            }
        } else {
            let start = lockStartDate()
            let total = endTime.timeIntervalSince(start)
            let elapsed = Date().timeIntervalSince(start)
            progress = total > 0 ? CGFloat(elapsed / total) : 0
        }
        let clamped = min(max(progress, 0), 1)
        for fill in progressFills {
            fill.constant = progressTrackWidth * clamped
        }
        for track in progressTracks {
            track.isHidden = showClock
        }

        let clockFormatter = DateFormatter()
        clockFormatter.dateFormat = "h:mm"
        let clockText = clockFormatter.string(from: Date())
        for label in clockLabels {
            label.stringValue = clockText
        }

        if showClock {

            let unlockFormatter = DateFormatter()
            unlockFormatter.dateFormat = "h:mm a"
            let noteTime = phaseEnd ?? endTime
            let isBreakNext = phaseEnd != nil && noteTime < endTime
            let unlockText = (isBreakNext ? "Break at " : "Unlocks at ")
                + unlockFormatter.string(from: noteTime)

            for label in countdownLabels {
                label.stringValue = clockText
            }
            for note in unlockNoteLabels {
                note.stringValue = unlockText
                note.isHidden = false
            }
        } else {
            let remaining = max(0, Int(target.timeIntervalSinceNow))
            let h = remaining / 3600
            let m = (remaining % 3600) / 60
            let s = remaining % 60
            let text = h >= 1
                ? String(format: "%d:%02d:%02d", h, m, s)
                : String(format: "%02d:%02d", m, s)
            for label in countdownLabels {
                label.stringValue = text
            }
            for note in unlockNoteLabels {
                note.stringValue = ""  // keep its space so the layout doesn't jump when toggling
            }
        }
    }

    // MARK: Spotify

    func spotify(_ body: String) {
        let script = "if application \"Spotify\" is running then\n\(body)\nend if"
        ScriptRunner.shared.run(script) { _ in }
    }

    func togglePlayPause() {
        // Optimistically flip the icon, then send the command.
        isPlaying.toggle()
        updatePlayPauseIcon()
        sessionPanel?.setPlaying(isPlaying)
        spotify("tell application \"Spotify\" to playpause")
    }

    func updatePlayPauseIcon() {
        guard let button = playPauseButton else { return }
        let name = isPlaying ? "pause.fill" : "play.fill"
        let config = NSImage.SymbolConfiguration(pointSize: 44, weight: .bold)
        button.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    @objc func volumeSliderChanged(_ sender: NSSlider) {
        volumeDraggingUntil = Date().addingTimeInterval(0.6)
        SystemVolume.set(Float(sender.doubleValue / 100))
    }

    func syncSystemVolume() {
        guard let slider = volumeSlider, let row = volumeRow else { return }
        if Date() < volumeDraggingUntil { return }
        guard let v = SystemVolume.get(), spotifyRunning else {
            row.isHidden = true
            return
        }
        row.isHidden = false
        let target = Double(v * 100)
        if abs(slider.doubleValue - target) > 0.5 {
            slider.doubleValue = target
        }
    }

    func openSpotify() {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-g", "-j", "-a", "Spotify"]
        try? proc.run()
    }

    func pollNowPlaying() {
        let script = """
        if application "Spotify" is running then
          tell application "Spotify"
            if player state is stopped then return "STOPPED"
            return (name of current track) & " — " & (artist of current track) & "|" & (player state as string) & "|" & (artwork url of current track)
          end tell
        else
          return "NOTRUNNING"
        end if
        """
        // Skip a poll while the last one is still running (a slow Spotify would pile them up)
        guard !nowPlayingInFlight else { return }
        nowPlayingInFlight = true
        ScriptRunner.shared.run(script) { raw in
            self.nowPlayingInFlight = false
            let result = raw ?? ""
            if result == "NOTRUNNING" {
                self.sessionPanel?.updateTrack(text: "Spotify isn't open", playing: false, spotifyRunning: false)
            } else if result == "STOPPED" || result.isEmpty {
                self.sessionPanel?.updateTrack(text: "Nothing playing", playing: false, spotifyRunning: true)
            } else {
                let parts = result.components(separatedBy: "|")
                let playing = parts.count > 1 && parts[1] == "playing"
                self.sessionPanel?.updateTrack(text: parts[0], playing: playing, spotifyRunning: true)
                self.isPlaying = playing
            }
            // Album art feeds both the lock screen and the timer bar, so load it before the
            // lock-screen-only part below (the lock windows don't exist during an app lock).
            if result == "NOTRUNNING" || result == "STOPPED" || result.isEmpty {
                self.clearArt()
            } else {
                let parts = result.components(separatedBy: "|")
                let artURL = parts.count > 2 ? parts[2] : ""
                if artURL.isEmpty { self.clearArt() } else { self.loadArt(urlString: artURL) }
            }
            guard let trackLabel = self.trackLabel else { return }
            self.spotifyRunning = (result != "NOTRUNNING")
            self.transportRow?.isHidden = !self.spotifyRunning
            self.syncSystemVolume()
            if result == "NOTRUNNING" {
                trackLabel.stringValue = "Spotify isn't open"
                self.openSpotifyButton?.isHidden = false
                if let player = trackLabel.superview as? NSStackView {
                    player.setCustomSpacing(12, after: trackLabel)
                }
            } else if result == "STOPPED" || result.isEmpty {
                trackLabel.stringValue = "Nothing playing"
                self.openSpotifyButton?.isHidden = true
                if let player = trackLabel.superview as? NSStackView {
                    player.setCustomSpacing(26, after: trackLabel)
                }
            } else {
                if let player = trackLabel.superview as? NSStackView {
                    player.setCustomSpacing(26, after: trackLabel)
                }
                let parts = result.components(separatedBy: "|")
                trackLabel.stringValue = parts.first ?? result
                self.openSpotifyButton?.isHidden = true
                if parts.count > 1 {
                    self.isPlaying = (parts[1] == "playing")
                    self.updatePlayPauseIcon()
                }
            }
        }
    }

    // MARK: Battery

    func refreshBattery() {
        guard let snapshot = readBattery() else {
            for v in batteryImageViews { v.isHidden = true }
            for l in batteryLabels { l.isHidden = true }
            return
        }
        let symbol: String
        if snapshot.charging {
            symbol = "battery.100percent.bolt"
        } else if snapshot.percent >= 88 {
            symbol = "battery.100percent"
        } else if snapshot.percent >= 63 {
            symbol = "battery.75percent"
        } else if snapshot.percent >= 38 {
            symbol = "battery.50percent"
        } else if snapshot.percent >= 13 {
            symbol = "battery.25percent"
        } else {
            symbol = "battery.0percent"
        }
        let tint: NSColor
        if snapshot.charging {
            tint = .systemGreen
        } else if snapshot.percent <= 20 {
            tint = .systemRed
        } else {
            tint = .white
        }
        let config = NSImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        for v in batteryImageViews {
            v.image = image
            v.contentTintColor = tint
            v.isHidden = false
        }
        for l in batteryLabels {
            l.stringValue = "\(snapshot.percent)%"
            l.isHidden = false
        }
    }

    struct BatterySnapshot {
        let percent: Int
        let charging: Bool
    }

    func readBattery() -> BatterySnapshot? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return nil }
        guard let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            guard let type = desc[kIOPSTypeKey] as? String, type == kIOPSInternalBatteryType else {
                continue
            }
            let current = desc[kIOPSCurrentCapacityKey] as? Int ?? 0
            let maxCap = desc[kIOPSMaxCapacityKey] as? Int ?? 100
            guard maxCap > 0 else { continue }
            let percent = Int((Double(current) / Double(maxCap) * 100.0).rounded())
            let charging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
            let onAC = (desc[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            return BatterySnapshot(percent: max(0, min(100, percent)), charging: charging || onAC)
        }
        return nil
    }

    // MARK: Album art

    // Shown in the cover slot when there's no artwork (Spotify closed / nothing playing)
    static let placeholderArt: NSImage = {
        NSImage(size: NSSize(width: 240, height: 240), flipped: false) { rect in
            NSColor.white.withAlphaComponent(0.07).setFill()
            rect.fill()
            let cfg = NSImage.SymbolConfiguration(pointSize: 72, weight: .light)
                .applying(NSImage.SymbolConfiguration(paletteColors: [NSColor.white.withAlphaComponent(0.3)]))
            if let note = NSImage(systemSymbolName: "music.note", accessibilityDescription: nil)?
                .withSymbolConfiguration(cfg) {
                let sz = note.size
                note.draw(in: NSRect(x: rect.midX - sz.width / 2, y: rect.midY - sz.height / 2,
                                     width: sz.width, height: sz.height))
            }
            return true
        }
    }()

    func clearArt() {
        currentArtURL = nil
        currentArt = nil
        blurredArt = nil
        applyArt()
    }

    func loadArt(urlString: String) {
        if urlString == currentArtURL { return }
        currentArtURL = urlString
        guard let url = URL(string: urlString) else {
            clearArt()
            return
        }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard self.currentArtURL == urlString else { return }
                guard let data = data, let image = NSImage(data: data) else {
                    self.currentArt = nil
                    self.blurredArt = nil
                    self.applyArt()
                    return
                }
                self.currentArt = image
                self.blurredArt = self.makeBlurred(image)
                self.applyArt()
            }
        }.resume()
    }

    func makeBlurred(_ image: NSImage) -> CGImage? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let ci = CIImage(cgImage: cg)
        let extent = ci.extent
        guard let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
        filter.setValue(ci.clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(50.0, forKey: kCIInputRadiusKey)
        guard let output = filter.outputImage else { return nil }
        let cropped = output.cropped(to: extent)
        return AppDelegate.ciContext.createCGImage(cropped, from: extent)
    }

    func applyArt() {
        sessionPanel?.setArtwork(currentArt)
        let transition = CATransition()
        transition.type = .fade
        transition.duration = 0.6
        for layer in artLayers {
            layer.add(transition, forKey: "artFade")
            layer.contents = blurredArt
        }
        for layer in dimLayers {
            layer.isHidden = (blurredArt == nil)
        }
        if currentArt == nil {
            coverView?.isHidden = true
            coverContainer?.isHidden = true
        } else {
            coverView?.image = currentArt
            coverView?.isHidden = false
            coverContainer?.isHidden = false
        }
    }

    // MARK: Passcode

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        let digits = field.stringValue.filter { $0.isNumber }
        let limited = String(digits.prefix(40))
        if field.stringValue != limited {
            field.stringValue = limited
        }
        passCountLabel?.stringValue = "\(limited.count) / 40"
    }

    func passcodeMatches(_ entered: String) -> Bool {
        let digits = String(entered.filter { $0.isASCII && $0.isNumber })
        guard let expected = session?.passcodeHash else { return false }
        let digest = SHA256.hash(data: Data(digits.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return hex == expected
    }

    @objc func attemptUnlock() {
        guard let field = passField, field.isEnabled else { return }
        if Date() < fieldDisabledUntil { return }
        // Text pasted or set without a change event can still contain spaces
        let entered = String(field.stringValue.filter { $0.isASCII && $0.isNumber })
        guard session?.passcodeHash != nil else { return }
        if passcodeMatches(entered) {
            cleanupAndExit(outcome: .code, token: entered)
        } else {
            field.stringValue = ""
            passCountLabel?.stringValue = "0 / 40"
            errorLabel?.stringValue = "Wrong passcode"
            errorLabel?.isHidden = false
            field.isEnabled = false
            unlockButton?.isEnabled = false
            fieldDisabledUntil = Date().addingTimeInterval(10)
            errorClearWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self = self else { return }
                    self.errorLabel?.stringValue = ""
                    self.errorLabel?.isHidden = true
                    if self.session?.passcodeHash != nil {
                        self.passField?.isEnabled = true
                        self.unlockButton?.isEnabled = true
                    }
                }
            }
            errorClearWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
        }
    }
}

// MARK: - Emergency passes

extension AppDelegate {
    /// The session's pass allowance, as it was when the lock started.
    var sessionPasses: PassPolicy {
        PassPolicy.parse(session?.files[passesFile.path] ?? "")
    }

    /// Now for the weekly pass count: setting the clock forward a week doesn't free up a pass.
    var passNow: Date { session?.trustedNow ?? Date() }

    /// Text for the pass button, or nil when there's no pass to use.
    var passButtonTitle: String? {
        sessionPasses.remaining(at: passNow) > 0 ? "Use emergency pass" : nil
    }

    /// Ends the lock with a pass, if one is left this week.
    func useEmergencyPass() {
        guard let used = sessionPasses.using(at: passNow) else {
            flLog("pass: none left")
            return
        }
        flLog("pass: used, \(used.remaining(at: passNow)) left")
        // Recorded after the session's files stop being guarded (the lock is over by then)
        session?.finish()
        try? PassStore.save(used)
        cleanupAndExit(outcome: .pass, token: "pass")
    }
}

// MARK: - Button handler

final class ButtonHandler: NSObject {
    let action: () -> Void
    init(action: @escaping () -> Void) { self.action = action }
    @objc func fire() { action() }
}

// MARK: - Setup mode

@MainActor
func runSetup() -> Never {
    NSApp.setActivationPolicy(.regular)
    NSApp.activate(ignoringOtherApps: true)

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    proc.arguments = ["-e", "tell application \"Spotify\" to get player state"]
    let out = Pipe()
    let err = Pipe()
    proc.standardOutput = out
    proc.standardError = err
    var message = ""
    do {
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus == 0 {
            message = "Spotify control works"
        } else {
            let data = err.fileHandleForReading.readDataToEndOfFile()
            let s = String(data: data, encoding: .utf8) ?? ""
            message = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if message.isEmpty { message = "Spotify control failed" }
        }
    } catch {
        message = error.localizedDescription
    }

    let alert = NSAlert()
    alert.messageText = "FocusLock Setup"
    alert.informativeText = message
    alert.addButton(withTitle: "OK")
    alert.runModal()
    exit(0)
}

// MARK: - Entry

@main
struct Main {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--cli") {
            FeatureCLI.run(Array(args[(i + 1)...]))
        }
        if args.contains("--scheduler") {
            Scheduler.tick()
            exit(0)
        }
        if args.contains("--setup") {
            _ = NSApplication.shared
            runSetup()
        }
        // launchd starts the lock with --lock. A lock that's still running counts too, so a lock
        // started before --lock existed (its login item has no flag) still comes back after a restart.
        let lockActive: Bool = {
            guard let s = try? String(contentsOf: stateFile, encoding: .utf8),
                  let t = TimeInterval(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
            return Date(timeIntervalSince1970: t) > Date()
        }() || CodeCustody.sessionActive
        // The login agent for the menu bar item: a running lock shows its own
        if args.contains("--menubar") && lockActive { exit(0) }
        guard args.contains("--lock") || lockActive else {
            // Opened from Finder/Dock: show the launcher window. At login: just the menu bar item.
            LauncherController.run(hidden: args.contains("--menubar"))
            return
        }
        // Opened from Finder or the Dock while the lock is already running (during a break, say):
        // bring that lock forward rather than starting a second one
        if !args.contains("--lock") {
            let me = ProcessInfo.processInfo.processIdentifier
            if let running = NSWorkspace.shared.runningApplications.first(where: {
                $0.bundleIdentifier == Bundle.main.bundleIdentifier && $0.processIdentifier != me
            }) {
                running.activate()
                exit(0)
            }
        }
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
