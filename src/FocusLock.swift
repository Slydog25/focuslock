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

// Must match the zsh CLI's normalise_phrase exactly.
func normalisePhrase(_ text: String) -> String {
    var s = text
    s = s.replacingOccurrences(of: "\u{2019}", with: "'")
    s = s.replacingOccurrences(of: "\u{2018}", with: "'")
    s = s.replacingOccurrences(of: "\u{201C}", with: "\"")
    s = s.replacingOccurrences(of: "\u{201D}", with: "\"")
    s = s.lowercased()
    return s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}

func sha256Hex(_ text: String) -> String {
    let digest = SHA256.hash(data: Data(text.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
}

func ensureSupportDir() {
    try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
}

// MARK: - Pomodoro

// Must match the CLI/launcher: one line "FOCUS_SECS BREAK_SECS ROUNDS START_EPOCH".
struct Pomodoro {
    let focus: TimeInterval
    let brk: TimeInterval
    let rounds: Int
    let start: Date

    static func load() -> Pomodoro? {
        guard let str = try? String(contentsOf: pomodoroFile, encoding: .utf8) else { return nil }
        let parts = str.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
        guard parts.count == 4,
              let focus = TimeInterval(parts[0]), focus > 0,
              let brk = TimeInterval(parts[1]), brk >= 0,
              let rounds = Int(parts[2]), rounds > 0,
              let startEpoch = TimeInterval(parts[3]) else { return nil }
        return Pomodoro(focus: focus, brk: brk, rounds: rounds,
                        start: Date(timeIntervalSince1970: startEpoch))
    }

    func phase(at now: Date) -> (isBreak: Bool, round: Int, phaseEnd: Date) {
        let cycle = focus + brk
        let e = now.timeIntervalSince(start)
        let r = Int(floor(e / cycle))
        let within = e - Double(r) * cycle
        if within < focus {
            let end = start.addingTimeInterval(Double(r) * cycle + focus)
            return (false, r + 1, end)
        } else {
            let end = start.addingTimeInterval(Double(r + 1) * cycle)
            return (true, r + 1, end)
        }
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
    static let shared = ScriptRunner()
    private let queue = DispatchQueue(label: "com.focuslock.script")

    func run(_ script: String, completion: @escaping (String) -> Void) {
        queue.async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", script]
            let out = Pipe()
            let err = Pipe()
            proc.standardOutput = out
            proc.standardError = err
            do {
                try proc.run()
            } catch {
                DispatchQueue.main.async { completion("") }
                return
            }
            let deadline = Date().addingTimeInterval(3)
            while proc.isRunning && Date() < deadline {
                usleep(20_000)
            }
            if proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
                DispatchQueue.main.async { completion("") }
                return
            }
            let data = out.fileHandleForReading.readDataToEndOfFile()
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
    private let onMatch: () -> Void
    private let onStatus: (Status) -> Void

    init(onMatch: @escaping () -> Void, onStatus: @escaping (Status) -> Void) {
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
        guard FileManager.default.fileExists(atPath: textPhraseFile.path) else {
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

            let sql = "SELECT ROWID, text, attributedBody FROM message WHERE ROWID > ? ORDER BY ROWID LIMIT 500"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                sqlite3_finalize(stmt)
                sqlite3_close(db)
                DispatchQueue.main.async { self.onStatus(.needsFullDiskAccess) }
                return
            }
            sqlite3_bind_int64(stmt, 1, self.lastRowID ?? 0)

            var maxSeen = self.lastRowID ?? 0
            var matched = false
            while sqlite3_step(stmt) == SQLITE_ROW {
                let rowID = sqlite3_column_int64(stmt, 0)
                if rowID > maxSeen { maxSeen = rowID }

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
                    if TextWatcher.messageContainsPhrase(t, expectedHash: expected) {
                        matched = true
                    }
                }
            }
            sqlite3_finalize(stmt)
            sqlite3_close(db)

            self.lastRowID = maxSeen
            self.saveBaseline(maxSeen)

            DispatchQueue.main.async {
                self.onStatus(.on)
                if matched { self.onMatch() }
            }
        }
    }

    // Only the phrase's hash is stored, so "contains" means: some run of consecutive words in the
    // message, joined with spaces or with no spaces, hashes to it. Covers the phrase on its own,
    // the code with or without its 5-digit gaps, a doubled paste, and extra words or punctuation.
    static func messageContainsPhrase(_ text: String, expectedHash: String) -> Bool {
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
                if sha256Hex(spaced) == expectedHash || sha256Hex(joined) == expectedHash { return true }
            }
        }
        return false
    }

    private func readExpectedHash() -> String? {
        guard let str = try? String(contentsOf: textPhraseFile, encoding: .utf8) else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    // attributedBody blobs are NSKeyedArchiver/typedstream data. Only attempt
    // NSUnarchiver when the blob has the expected "streamtyped" header.
    static func decodeAttributedBody(_ data: Data) -> String? {
        let header: [UInt8] = [0x04, 0x0B] + Array("streamtyped".utf8)
        guard data.count >= header.count else { return nil }
        let prefix = [UInt8](data.prefix(header.count))
        guard prefix == header else { return nil }
        guard let obj = NSUnarchiver.unarchiveObject(with: data) as? NSAttributedString else {
            return nil
        }
        return obj.string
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
    let artLayer = CALayer()
    let dimLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true

        artLayer.contentsGravity = .resizeAspectFill
        artLayer.masksToBounds = true
        artLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        artLayer.frame = bounds

        dimLayer.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        dimLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        dimLayer.frame = bounds
        dimLayer.isHidden = true

        layer?.addSublayer(artLayer)
        layer?.addSublayer(dimLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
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

    // Pomodoro
    var pomodoro: Pomodoro?
    var inBreak = false
    var breakPanel: NSPanel?
    var breakLabel: NSTextField?
    var breakSubLabel: NSTextField?
    var focusTitleLabels: [NSTextField] = []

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
        guard let end = readEndTime(), end > Date() else {
            cleanupAndExit()
        }
        endTime = end

        buildWindows()
        applyKiosk()
        mainWindow?.makeKeyAndOrderFront(nil)
        if let field = passField {
            mainWindow?.makeFirstResponder(field)
        }
        tick()
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification,
                                               object: nil)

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
            onMatch: { [weak self] in
                Task { @MainActor in self?.cleanupAndExit() }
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
        if !inBreak { applyKiosk() }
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

    func readEndTime() -> Date? {
        guard let str = try? String(contentsOf: stateFile, encoding: .utf8) else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let secs = TimeInterval(trimmed) else { return nil }
        return Date(timeIntervalSince1970: secs)
    }

    func cleanupAndExit() -> Never {
        textWatcher?.stop()
        try? FileManager.default.removeItem(at: stateFile)
        try? FileManager.default.removeItem(at: pomodoroFile)
        try? FileManager.default.removeItem(at: msgRowIDFile)
        try? FileManager.default.removeItem(at: agentPlist)
        allowQuit = true
        exit(0)
    }

    // MARK: Windows

    @objc func screensChanged() {
        if inBreak { return }   // exitBreak() rebuilds the windows for the new screens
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
        coverView = nil
        mainWindow = nil
        playPauseButton = nil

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
            let countdown = makeLabel("00:00:00", size: 96, color: .white)
            countdown.font = NSFont.monospacedDigitSystemFont(ofSize: 96, weight: .light)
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

            let unlockNote = makeLabel("", size: 17, color: NSColor.white.withAlphaComponent(0.7))
            applyShadow(unlockNote)
            stack.addArrangedSubview(unlockNote)
            unlockNoteLabels.append(unlockNote)
            stack.setCustomSpacing(0, after: countdownContainer)
            return countdown
        }

        if isMain {
            // Three sections: timer at the top (clear of the notch), the player
            // centred in the space between, and emergency unlock along the bottom.

            // --- Header ---
            let header = column(4)
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: safeTop + 76).isActive = true

            let focusLabel = makeLabel("", size: 13, color: .white)
            focusLabel.attributedStringValue = NSAttributedString(string: "FOCUS MODE", attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: NSColor.white.withAlphaComponent(0.6),
                .kern: 2.5])
            applyShadow(focusLabel)
            header.addArrangedSubview(focusLabel)
            focusTitleLabels.append(focusLabel)
            _ = makeCountdown(into: header)

            // --- Bottom: emergency unlock ---
            let bottom = column(10)
            bottom.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -44).isActive = true

            let emergency = makeLabel("Emergency unlock", size: 13, color: NSColor.white.withAlphaComponent(0.55))
            bottom.addArrangedSubview(emergency)

            let fieldContainer = NSView()
            fieldContainer.translatesAutoresizingMaskIntoConstraints = false
            fieldContainer.widthAnchor.constraint(equalToConstant: 440).isActive = true
            fieldContainer.heightAnchor.constraint(equalToConstant: 44).isActive = true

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
            field.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
            field.layer?.cornerRadius = 22
            field.layer?.borderWidth = 1
            field.layer?.borderColor = NSColor.white.withAlphaComponent(0.15).cgColor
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
            updateTextStatus(lastTextStatus)

            if !FileManager.default.fileExists(atPath: hashFile.path) {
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

            let cover = NSImageView()
            cover.focusRingType = .none
            cover.imageFrameStyle = .none
            cover.isEditable = false
            cover.refusesFirstResponder = true
            cover.translatesAutoresizingMaskIntoConstraints = false
            let coverSide = cover.widthAnchor.constraint(equalToConstant: 240)
            coverSide.priority = .init(740)   // may shrink on short screens
            coverSide.isActive = true
            cover.widthAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
            // Never let a big artwork's own pixel size push the layout (it stretched the window)
            cover.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
            for o in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
                cover.setContentCompressionResistancePriority(.init(100), for: o)
                cover.setContentHuggingPriority(.init(100), for: o)
            }
            cover.heightAnchor.constraint(equalTo: cover.widthAnchor).isActive = true
            cover.imageScaling = .scaleProportionallyUpOrDown
            cover.wantsLayer = true
            cover.layer?.cornerRadius = 14
            cover.layer?.masksToBounds = true
            cover.isHidden = true
            coverView = cover
            player.addArrangedSubview(cover)
            player.setCustomSpacing(24, after: cover)

            trackLabel = makeLabel("Spotify isn't open", size: 22, color: .white)
            trackLabel.font = NSFont.systemFont(ofSize: 22, weight: .medium)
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
        if let end = readEndTime() {
            endTime = end
        } else {
            cleanupAndExit()
        }
        if Date() >= endTime {
            cleanupAndExit()
        }

        pomodoro = Pomodoro.load()
        if let session = pomodoro {
            let phase = session.phase(at: Date())
            if phase.isBreak && !inBreak {
                enterBreak()
            } else if !phase.isBreak && inBreak {
                exitBreak()
            }
            if inBreak {
                updateBreakPanel(session: session, phase: phase)
                return
            }
        } else if inBreak {
            exitBreak()
        }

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

    // MARK: Pomodoro break

    func enterBreak() {
        inBreak = true
        for w in windows { w.orderOut(nil) }
        NSApp.presentationOptions = []
        NSSound(named: "Glass")?.play()
        showBreakPanel()
        NSApp.deactivate()   // give the keyboard back to whatever app is underneath
    }

    func exitBreak() {
        inBreak = false
        breakPanel?.orderOut(nil)
        breakPanel?.close()
        breakPanel = nil
        breakLabel = nil
        breakSubLabel = nil
        NSSound(named: "Glass")?.play()
        buildWindows()
        applyKiosk()
        NSApp.activate(ignoringOtherApps: true)
        mainWindow?.makeKeyAndOrderFront(nil)
        if let field = passField {
            mainWindow?.makeFirstResponder(field)
        }
    }

    func showBreakPanel() {
        if breakPanel != nil { return }

        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 250, height: 64),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isMovableByWindowBackground = true
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.isReleasedWhenClosed = false

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 250, height: 64))
        effect.material = .hudWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: effect.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: effect.centerYAnchor)
        ])

        let title = NSTextField(labelWithString: "Break · 0:00")
        title.font = NSFont.monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        title.textColor = .white
        title.alignment = .center
        stack.addArrangedSubview(title)
        breakLabel = title

        let sub = NSTextField(labelWithString: "")
        sub.font = NSFont.systemFont(ofSize: 12)
        sub.textColor = NSColor.white.withAlphaComponent(0.7)
        sub.alignment = .center
        stack.addArrangedSubview(sub)
        breakSubLabel = sub

        panel.contentView = effect

        if let screen = NSScreen.screens.first {
            let vf = screen.visibleFrame
            let x = vf.maxX - 250 - 16
            let y = vf.maxY - 64 - 16
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }

        panel.orderFrontRegardless()
        breakPanel = panel
    }

    func updateBreakPanel(session: Pomodoro, phase: (isBreak: Bool, round: Int, phaseEnd: Date)) {
        guard let label = breakLabel, let sub = breakSubLabel else { return }
        let remaining = max(0, Int(phase.phaseEnd.timeIntervalSinceNow.rounded(.up)))
        let m = remaining / 60
        let s = remaining % 60
        label.stringValue = String(format: "Break · %d:%02d", m, s)
        let nextRound = min(phase.round + 1, session.rounds)
        sub.stringValue = "Locks again for round \(nextRound) of \(session.rounds)"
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

        for label in focusTitleLabels {
            if let session = pomodoro {
                let phase = session.phase(at: Date())
                let round = min(max(phase.round, 1), session.rounds)
                label.attributedStringValue = NSAttributedString(
                    string: "ROUND \(round) OF \(session.rounds)", attributes: [
                        .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                        .foregroundColor: NSColor.white.withAlphaComponent(0.6),
                        .kern: 2.5])
            } else {
                label.attributedStringValue = NSAttributedString(
                    string: "FOCUS MODE", attributes: [
                        .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                        .foregroundColor: NSColor.white.withAlphaComponent(0.6),
                        .kern: 2.5])
            }
        }

        if showClock {
            let clockFormatter = DateFormatter()
            clockFormatter.dateFormat = "h:mm"
            let clockText = clockFormatter.string(from: Date())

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
            let text = String(format: "%02d:%02d:%02d", h, m, s)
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
        ScriptRunner.shared.run(script) { result in
            guard let trackLabel = self.trackLabel else { return }
            self.spotifyRunning = (result != "NOTRUNNING")
            self.transportRow?.isHidden = !self.spotifyRunning
            self.syncSystemVolume()
            if result == "NOTRUNNING" {
                trackLabel.stringValue = "Spotify isn't open"
                self.openSpotifyButton?.isHidden = false
                self.clearArt()
            } else if result == "STOPPED" || result.isEmpty {
                trackLabel.stringValue = "Nothing playing"
                self.openSpotifyButton?.isHidden = true
                self.clearArt()
            } else {
                let parts = result.components(separatedBy: "|")
                trackLabel.stringValue = parts.first ?? result
                self.openSpotifyButton?.isHidden = true
                if parts.count > 1 {
                    self.isPlaying = (parts[1] == "playing")
                    self.updatePlayPauseIcon()
                }
                let artURL = parts.count > 2 ? parts[2] : ""
                if artURL.isEmpty {
                    self.clearArt()
                } else {
                    self.loadArt(urlString: artURL)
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
        coverView?.image = currentArt
        coverView?.isHidden = false
        if currentArt == nil { coverView?.image = AppDelegate.placeholderArt }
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

    @objc func attemptUnlock() {
        guard let field = passField, field.isEnabled else { return }
        if Date() < fieldDisabledUntil { return }
        // Text pasted or set without a change event can still contain spaces
        let entered = String(field.stringValue.filter { $0.isASCII && $0.isNumber })
        guard let stored = try? String(contentsOf: hashFile, encoding: .utf8) else { return }
        let expected = stored.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digest = SHA256.hash(data: Data(entered.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        if hex == expected {
            cleanupAndExit()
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
                    if FileManager.default.fileExists(atPath: hashFile.path) {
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
        }()
        guard args.contains("--lock") || lockActive else {
            LauncherController.run()   // opened from Finder/Dock: show the launcher window
            return
        }
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
