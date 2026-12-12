// Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
// The launcher window's SwiftUI views. The model is LauncherModel in Launcher.swift.
import SwiftUI
import Charts
import AppKit

// MARK: - Local state

/// View-local state. Used in place of @State, whose macro needs Xcode (the command line tools,
/// which build.sh uses, don't ship the SwiftUI macro plugin).
final class Box<T>: ObservableObject {
    @Published var value: T
    init(_ value: T) { self.value = value }
}

// MARK: - Look

enum Theme {
    // System colors, as in FocusLock 1.x: the user's accent color on the standard dark window
    static let accent = Color.accentColor
    static let accentSoft = Color.accentColor.opacity(0.18)
    static let green = Color(nsColor: .systemGreen)
    static let amber = Color(nsColor: .systemOrange)
    static let red = Color(nsColor: .systemRed)
    static let card = Color.white.opacity(0.05)
    static let cardStroke = Color(nsColor: .separatorColor)
    static let background = Color(nsColor: .windowBackgroundColor)
}

struct Card<Content: View>: View {
    var padding: CGFloat = 18
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 14) { content }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.cardStroke))
    }
}

struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(.secondary)
    }
}

struct PageHeader: View {
    let title: String
    let subtitle: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 26, weight: .semibold)).tracking(-0.3)
            if let s = subtitle { Text(s).font(.system(size: 13)).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A selectable pill.
struct Chip: View {
    let title: String
    var symbol: String? = nil
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let s = symbol { Image(systemName: s).font(.system(size: 11, weight: .semibold)) }
                Text(title).font(.system(size: 12.5, weight: selected ? .semibold : .regular))
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Capsule().fill(selected ? Theme.accent.opacity(0.9) : Color.white.opacity(0.06)))
            .overlay(Capsule().strokeBorder(selected ? Color.clear : Color.white.opacity(0.08)))
            .foregroundStyle(selected ? Color.black.opacity(0.85) : Color.primary)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// A removable token (a website or keyword).
struct Token: View {
    let text: String
    var symbol: String = "globe"
    let onRemove: () -> Void
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(text).font(.system(size: 12))
            Button(action: onRemove) {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Remove")
        }
        .padding(.leading, 9).padding(.trailing, 8).padding(.vertical, 5)
        .background(Capsule().fill(Color.white.opacity(0.07)))
    }
}

/// Lays children out in rows, wrapping when a row is full.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 600
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxX: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > width { x = 0; y += rowH + spacing; rowH = 0 }
            x += s.width + spacing
            maxX = max(maxX, x - spacing)
            rowH = max(rowH, s.height)
        }
        return CGSize(width: min(maxX, width), height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX && x + s.width > bounds.maxX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            rowH = max(rowH, s.height)
        }
    }
}

struct AppIcon: View {
    let bundleID: String
    var size: CGFloat = 20
    var body: some View {
        Image(nsImage: LauncherModel.icon(for: bundleID)).resizable().frame(width: size, height: size)
    }
}

// MARK: - Root

struct LauncherRoot: View {
    @EnvironmentObject var model: LauncherModel

    var body: some View {
        HStack(spacing: 0) {
            Sidebar()
                .frame(width: 210)
                .background(Color(nsColor: .underPageBackgroundColor))
            Divider().opacity(0.4)
            ZStack {
                Theme.background
                switch model.page {
                case .focus: FocusPage()
                case .schedules: SchedulesPage()
                case .history: HistoryPage()
                case .settings: SettingsPage()
                }
            }
        }
        .ignoresSafeArea(edges: .top)
        .preferredColorScheme(.dark)
    }
}

struct Sidebar: View {
    @EnvironmentObject var model: LauncherModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("FocusLock").font(.system(size: 15, weight: .semibold)).lineLimit(1).fixedSize()
                    Text(statusLine).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 14).padding(.top, 48).padding(.bottom, 16)

            VStack(spacing: 2) {
                ForEach(LauncherPage.allCases) { p in SidebarRow(page: p, badge: badge(for: p)) }
            }
            .padding(.horizontal, 10)

            Spacer(minLength: 0)
            Button { TutorialController.shared.show() } label: {
                Label("How FocusLock works", systemImage: "questionmark.circle")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .padding(14)
        }
    }

    var statusLine: String {
        if let n = ScheduleStore.next(after: model.now) {
            let f = DateFormatter(); f.dateFormat = Calendar.current.isDateInToday(n.start) ? "h:mm a" : "EEE h:mm a"
            return "Next lock \(f.string(from: n.start))"
        }
        let s = model.summary
        return s.todaySeconds > 0 ? "\(FocusLockCore.describeSpan(s.todaySeconds)) focused today" : "Ready when you are"
    }

    func badge(for p: LauncherPage) -> Bool {
        switch p {
        case .settings: return model.savedCode == nil || model.netStatus == .needsUpdate
        default: return false
        }
    }
}

struct SidebarRow: View {
    @EnvironmentObject var model: LauncherModel
    let page: LauncherPage
    let badge: Bool
    @StateObject private var hover = Box(false)

    var body: some View {
        let selected = model.page == page
        Button { model.page = page } label: {
            HStack(spacing: 10) {
                Image(systemName: page.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? Color.white : Theme.accent)
                    .frame(width: 18)
                Text(page.title)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.white : Color.primary.opacity(0.85))
                Spacer()
                if badge { Circle().fill(Theme.amber).frame(width: 7, height: 7) }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8)
                .fill(selected ? Theme.accent.opacity(0.85) : (hover.value ? Color.white.opacity(0.06) : Color.clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hover.value = $0 }
    }
}

// MARK: - Focus

struct FocusPage: View {
    @EnvironmentObject var model: LauncherModel
    @StateObject private var showResearch = Box(false)
    @StateObject private var showSaveProfile = Box(false)

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    PageHeader(title: "Start a focus session", subtitle: subtitle)
                    if let u = model.update { UpdateBanner(info: u) }
                    lengthCard
                    Card {
                        HStack {
                            SectionLabel("What's locked")
                            Spacer()
                            profileMenu
                        }
                        SetupEditor(setup: $model.setup, onModeChange: { model.setMode($0) })
                    }
                }
                .padding(.horizontal, 28).padding(.top, 38).padding(.bottom, 20)
            }
            StartBar()
        }
        .sheet(isPresented: $showResearch.value) { ResearchSheet() }
        .sheet(isPresented: $showSaveProfile.value) {
            NameSheet(title: "Save as profile", prompt: "Profile name", initial: "", action: "Save") {
                model.saveCurrentAsProfile(named: $0)
            }
        }
    }

    var subtitle: String {
        if let n = ScheduleStore.next(after: model.now) {
            let f = DateFormatter(); f.dateFormat = "EEEE 'at' h:mm a"
            return "Next scheduled lock: \(n.schedule.name), \(f.string(from: n.start))"
        }
        return "Pick how long, then what to lock. Your code is the only way out early."
    }

    var profileMenu: some View {
        Menu {
            ForEach(model.profiles, id: \.id) { p in
                Button(p.name) { model.useProfile(p) }
            }
            if !model.profiles.isEmpty { Divider() }
            Button(model.profiles.isEmpty ? "Save this setup as a profile…" : "Save this setup as…") { showSaveProfile.value = true }
                .disabled(model.setupProblem != nil)
            if !model.profiles.isEmpty {
                Menu("Delete profile") {
                    ForEach(model.profiles, id: \.id) { p in
                        Button(p.name) { model.deleteProfile(p) }
                    }
                }
            }
        } label: {
            Label(model.setupLabel ?? "Profiles", systemImage: "square.stack.3d.up")
                .font(.system(size: 12))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Profiles are saved setups. Saving with an existing name updates that profile.")
    }

    var lengthCard: some View {
        Card {
            HStack {
                SectionLabel("How long")
                Spacer()
                Picker("", selection: $model.kind) {
                    ForEach(SessionKind.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 260)
            }
            switch model.kind {
            case .timer: TimerChooser()
            case .pomodoro: PomodoroChooser(showResearch: $showResearch.value)
            case .until: UntilChooser()
            }
        }
    }
}

struct TimerChooser: View {
    @EnvironmentObject var model: LauncherModel
    static let options = [15, 30, 45, 60, 90, 120, 180]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            FlowLayout(spacing: 8) {
                ForEach(Self.options, id: \.self) { m in
                    Chip(title: LauncherModel.span(m), selected: model.timerMinutes == m) { model.timerMinutes = m }
                }
            }
            HStack(spacing: 18) {
                Text("Custom").font(.system(size: 12)).foregroundStyle(.secondary)
                Stepper(value: Binding(get: { model.timerMinutes / 60 },
                                       set: { model.timerMinutes = min(720, max(1, $0 * 60 + model.timerMinutes % 60)) }),
                        in: 0...12) {
                    Text("\(model.timerMinutes / 60) hr").monospacedDigit().frame(width: 44, alignment: .trailing)
                }
                Stepper(value: Binding(get: { model.timerMinutes % 60 },
                                       set: { model.timerMinutes = min(720, max(1, (model.timerMinutes / 60) * 60 + $0)) }),
                        in: 0...55, step: 5) {
                    Text("\(model.timerMinutes % 60) min").monospacedDigit().frame(width: 52, alignment: .trailing)
                }
            }
        }
    }
}

struct PomodoroChooser: View {
    @EnvironmentObject var model: LauncherModel
    @Binding var showResearch: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                ForEach(Array(PomodoroPreset.all.enumerated()), id: \.offset) { i, p in
                    presetTile(title: p.name, detail: "\(p.focus)/\(p.breakMinutes) × \(p.rounds)", index: i)
                }
                presetTile(title: "Custom", detail: "Your own rhythm", index: PomodoroPreset.all.count)
            }
            if model.presetIndex == PomodoroPreset.all.count {
                HStack(spacing: 20) {
                    Stepper(value: $model.focusMinutes, in: 5...120, step: 5) { Text("Focus \(model.focusMinutes) min").monospacedDigit() }
                    Stepper(value: $model.breakMinutes, in: 1...30) { Text("Break \(model.breakMinutes) min").monospacedDigit() }
                    Stepper(value: $model.rounds, in: 1...12) { Text("\(model.rounds) rounds").monospacedDigit() }
                }
                .font(.system(size: 12.5))
            } else {
                Text(PomodoroPreset.all[model.presetIndex].why)
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Button("Why these? See the research") { showResearch = true }
                .buttonStyle(.plain).foregroundStyle(Theme.accent).font(.system(size: 12))
        }
    }

    func presetTile(title: String, detail: String, index: Int) -> some View {
        let selected = model.presetIndex == index
        return Button { model.presetIndex = index } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Theme.accentSoft : Color.white.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? Theme.accent : Color.white.opacity(0.07), lineWidth: selected ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct UntilChooser: View {
    @EnvironmentObject var model: LauncherModel
    var body: some View {
        HStack(alignment: .center, spacing: 18) {
            DatePicker("", selection: $model.untilDate, displayedComponents: .hourAndMinute)
                .datePickerStyle(.stepperField)
                .labelsHidden()
                .font(.system(size: 20, weight: .medium))
            if let t = model.untilTarget {
                Text("\(Calendar.current.isDateInToday(t) ? "today" : "tomorrow") · in \(LauncherModel.span(max(1, Int(t.timeIntervalSince(model.now) / 60))))")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            }
            Spacer()
            ForEach([(-15, "−15 min"), (15, "+15 min"), (60, "+1 hr")], id: \.0) { m, title in
                Button(title) { model.nudgeUntil(m) }.controlSize(.small)
            }
        }
    }
}

struct StartBar: View {
    @EnvironmentObject var model: LauncherModel
    var body: some View {
        let status = model.startStatus
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(summary).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text(status.text).font(.system(size: 12))
                    .foregroundStyle(status.ok ? Color.secondary : Theme.amber).lineLimit(2)
            }
            Spacer()
            Button(action: { model.start() }) {
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                    Text("Start")
                }
                .font(.system(size: 14, weight: .semibold))
                .padding(.horizontal, 22).padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(!status.ok || model.busy)
        }
        .padding(.horizontal, 28).padding(.vertical, 14)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) { Divider().opacity(0.6) }
    }

    var summary: String {
        let s = model.setup
        switch s.mode {
        case .screen: return "Whole screen"
        case .allow:
            let names = s.apps.prefix(3).map { AppLookup.name(for: $0) }
            return "Only " + (names.isEmpty ? "chosen apps" : names.joined(separator: ", ") + (s.apps.count > 3 ? " and more" : ""))
        case .block:
            var parts: [String] = s.categories.compactMap { BlockCategory.find($0)?.name.lowercased() }
            if !s.apps.isEmpty { parts.append(s.apps.count == 1 ? AppLookup.name(for: s.apps[0]) : "\(s.apps.count) apps") }
            if !s.sites.isEmpty { parts.append(s.sites.count == 1 ? s.sites[0] : "\(s.sites.count) websites") }
            return "Blocking " + (parts.isEmpty ? "distractions" : parts.joined(separator: ", "))
        }
    }
}

struct UpdateBanner: View {
    @EnvironmentObject var model: LauncherModel
    let info: ReleaseInfo
    var body: some View {
        HStack {
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(Theme.accent)
            Text("FocusLock \(info.version) is available.").font(.system(size: 13, weight: .medium))
            Spacer()
            Button("Skip This Version") { model.skipUpdate() }.controlSize(.small)
            Button("Download") { NSWorkspace.shared.open(info.url) }.controlSize(.small).buttonStyle(.borderedProminent)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.accentSoft))
    }
}

// MARK: - Setup editor

struct SetupEditor: View {
    @EnvironmentObject var model: LauncherModel
    @Binding var setup: FocusProfile
    /// Handles a mode change itself when set (the Focus page keeps separate lists per mode).
    var onModeChange: ((FocusProfile.Mode) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                modeTile(.screen, "Whole screen", "lock.display", "Only Spotify controls")
                modeTile(.allow, "Only these apps", "checkmark.shield", "Everything else is hidden")
                modeTile(.block, "Block distractions", "nosign", "The rest stays open")
            }
            switch setup.mode {
            case .screen:
                Text("The screen is covered on every display. Cmd-Tab, Force Quit, the Dock and the menu bar are blocked.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            case .allow: allowEditor
            case .block: blockEditor
            }
        }
    }

    func modeTile(_ mode: FocusProfile.Mode, _ title: String, _ symbol: String, _ detail: String) -> some View {
        let selected = setup.mode == mode
        return Button {
            if let f = onModeChange { f(mode) } else { setup.mode = mode }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: symbol).font(.system(size: 18, weight: .medium))
                    .foregroundStyle(selected ? Theme.accent : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: .semibold))
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Theme.accentSoft : Color.white.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? Theme.accent : Color.white.opacity(0.07), lineWidth: selected ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    var allowEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            AppListEditor(title: "Apps you can use", apps: $setup.apps)
            TokenEditor(title: "Websites", placeholder: "docs.google.com, desmos.com", symbol: "globe",
                        items: $setup.sites, normalise: FocusLockCore.normaliseSite,
                        hint: "Tabs on other sites switch back to an allowed one. Subdomains count: google.com allows all of Google. Leave empty if you don't need a browser.")
            if !setup.sites.isEmpty && !setup.apps.contains(where: { SupportedBrowser.find($0) != nil }) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.amber)
                    Text("Add a browser for these websites:").font(.system(size: 12))
                    ForEach(model.installedBrowsers, id: \.bundleID) { b in
                        Button { setup.apps.append(b.bundleID) } label: {
                            HStack(spacing: 4) { AppIcon(bundleID: b.bundleID, size: 14); Text(b.name) }
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    var blockEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Quick lists").font(.system(size: 12, weight: .medium))
                FlowLayout(spacing: 8) {
                    ForEach(BlockCategory.all, id: \.id) { c in
                        Chip(title: c.name, symbol: categorySymbol(c.id), selected: setup.categories.contains(c.id)) {
                            if let i = setup.categories.firstIndex(of: c.id) { setup.categories.remove(at: i) } else { setup.categories.append(c.id) }
                        }
                        .help(c.sites.joined(separator: ", "))
                    }
                }
            }
            AppListEditor(title: "Apps to block", apps: $setup.apps)
            TokenEditor(title: "Websites to block", placeholder: "reddit.com, youtube.com/shorts", symbol: "globe",
                        items: $setup.sites, normalise: FocusLockCore.normaliseSite,
                        hint: "A path such as youtube.com/shorts blocks just that part of a site.")
            TokenEditor(title: "Keywords", placeholder: "Words in a page's address, such as game", symbol: "textformat",
                        items: $setup.keywords, normalise: { s in
                            let k = s.lowercased().trimmingCharacters(in: .whitespaces)
                            return k.count >= 3 ? k : nil
                        }, hint: nil)
            NetworkToggle(on: $setup.network)
        }
    }

    func categorySymbol(_ id: String) -> String {
        switch id {
        case "social": return "bubble.left.and.bubble.right"
        case "video": return "play.rectangle"
        case "news": return "newspaper"
        case "shopping": return "cart"
        case "games": return "gamecontroller"
        default: return "circle"
        }
    }
}

struct NetworkToggle: View {
    @EnvironmentObject var model: LauncherModel
    @Binding var on: Bool
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: $on).toggleStyle(.switch).labelsHidden().controlSize(.small)
            VStack(alignment: .leading, spacing: 3) {
                Text("Block these websites in every browser and app").font(.system(size: 12.5, weight: .medium))
                Group {
                    switch model.netStatus {
                    case .installed:
                        Text("Uses FocusLock's website blocker. Without it, sites are blocked in Safari, Chrome, Arc, Brave, Edge and Vivaldi, and other browsers are hidden.")
                    case .needsUpdate:
                        Text("The website blocker needs an update.")
                    case .notInstalled:
                        Text("Needs FocusLock's website blocker, installed once with your password. Without it, sites are blocked in Safari, Chrome, Arc, Brave, Edge and Vivaldi, and other browsers are hidden.")
                    }
                }
                .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if on && model.netStatus != .installed {
                    Button(model.netStatus == .needsUpdate ? "Update blocker…" : "Install blocker…") { model.installBlocker() }
                        .controlSize(.small)
                }
            }
        }
    }
}

struct AppListEditor: View {
    @EnvironmentObject var model: LauncherModel
    let title: String
    @Binding var apps: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 12, weight: .medium))
            FlowLayout(spacing: 6) {
                ForEach(apps, id: \.self) { id in
                    HStack(spacing: 6) {
                        AppIcon(bundleID: id, size: 16)
                        Text(AppLookup.name(for: id)).font(.system(size: 12))
                        Button { apps.removeAll { $0 == id } } label: {
                            Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.leading, 6).padding(.trailing, 9).padding(.vertical, 4)
                    .background(Capsule().fill(Color.white.opacity(0.07)))
                }
                Menu {
                    let running = model.runningApps.filter { !apps.contains($0.id) }
                    if !running.isEmpty {
                        Section("Open apps") {
                            ForEach(running) { a in
                                Button { apps.append(a.id) } label: { Label { Text(a.name) } icon: { Image(nsImage: smallIcon(a.id)) } }
                            }
                        }
                    }
                    Divider()
                    Button("Choose from Applications…") {
                        if let id = model.chooseApp(), !apps.contains(id) { apps.append(id) }
                    }
                } label: {
                    Label("Add app", systemImage: "plus")
                        .font(.system(size: 12))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(apps.count >= 50)
            }
        }
    }

    func smallIcon(_ id: String) -> NSImage {
        let img = LauncherModel.icon(for: id).copy() as! NSImage
        img.size = NSSize(width: 16, height: 16)
        return img
    }
}

struct TokenEditor: View {
    let title: String
    let placeholder: String
    let symbol: String
    @Binding var items: [String]
    let normalise: (String) -> String?
    let hint: String?
    @StateObject private var text = Box("")
    @StateObject private var error = Box<String?>(nil)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 12, weight: .medium))
            if !items.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(items, id: \.self) { s in
                        Token(text: s, symbol: symbol) { items.removeAll { $0 == s } }
                    }
                }
            }
            HStack {
                TextField(placeholder, text: $text.value)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                Button("Add", action: add).disabled(text.value.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let e = error.value {
                Text(e).font(.system(size: 11.5)).foregroundStyle(Theme.amber)
            } else if let h = hint {
                Text(h).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    func add() {
        let parts = text.value.components(separatedBy: CharacterSet(charactersIn: ", \t\n\r")).filter { !$0.isEmpty }
        var bad: [String] = []
        for p in parts {
            if let n = normalise(p) {
                if !items.contains(n) && items.count < 100 { items.append(n) }
            } else {
                bad.append(p)
            }
        }
        error.value = bad.isEmpty ? nil : "Not recognised: \(bad.joined(separator: ", "))"
        text.value = bad.joined(separator: ", ")
    }
}

struct NameSheet: View {
    @Environment(\.dismiss) var dismiss
    let title: String
    let prompt: String
    let initial: String
    let action: String
    let onSave: (String) -> Void
    @StateObject private var name = Box("")

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.system(size: 16, weight: .semibold))
            TextField(prompt, text: $name.value).textFieldStyle(.roundedBorder).frame(width: 300)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action) { onSave(name.value); dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.value.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(22)
        .onAppear { name.value = initial }
    }
}

struct ResearchSheet: View {
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Pomodoro settings and the research behind them").font(.system(size: 17, weight: .semibold))
                    ForEach(PomodoroPreset.all, id: \.name) { p in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(p.name).font(.system(size: 13, weight: .semibold))
                                Text(p.settings).font(.system(size: 12)).foregroundStyle(.secondary)
                            }
                            Text(p.why).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                            Text(p.evidence).font(.system(size: 11.5)).foregroundStyle(Theme.accent)
                        }
                    }
                    Divider()
                    Text("What the studies found").font(.system(size: 14, weight: .semibold))
                    ForEach(ResearchSource.all, id: \.title) { s in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(s.title).font(.system(size: 13, weight: .semibold))
                                if let url = URL(string: s.url) { Link("Read", destination: url).font(.system(size: 12)) }
                            }
                            Text(s.summary).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Text("Bottom line: plan your breaks in advance rather than waiting until you feel tired. Past that, the exact numbers matter less than finding a rhythm you can keep. If a setup feels draining, try longer blocks.")
                        .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                }
                .padding(24)
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
                .padding(16)
        }
        .frame(width: 560, height: 560)
    }
}

// MARK: - Schedules

struct SchedulesPage: View {
    @EnvironmentObject var model: LauncherModel
    @StateObject private var editing = Box<FocusSchedule?>(nil)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .bottom) {
                    PageHeader(title: "Schedules", subtitle: "Locks that start by themselves every week. If your Mac is asleep at the start, the lock begins when it wakes, for the time that's left.")
                    Button { editing.value = newSchedule() } label: { Label("New schedule", systemImage: "plus") }
                        .buttonStyle(.borderedProminent)
                }
                if model.schedules.isEmpty {
                    EmptyState(symbol: "calendar.badge.clock", title: "No schedules yet",
                               text: "Lock social media every weekday morning, or your whole screen every night at 11.")
                }
                ForEach(model.schedules, id: \.id) { s in
                    ScheduleRow(schedule: s, onEdit: { editing.value = s })
                }
                if !model.schedules.isEmpty {
                    Text("A scheduled lock ends like any other: when its time is up, with your code, or with an emergency pass. Ending one early doesn't start it again in the same window.")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 28).padding(.top, 38).padding(.bottom, 24)
        }
        .sheet(item: $editing.value) { s in ScheduleEditor(schedule: s) }
    }

    func newSchedule() -> FocusSchedule {
        FocusSchedule(id: UUID().uuidString, name: "Morning focus", days: [2, 3, 4, 5, 6], start: 9 * 60, end: 12 * 60,
                      profile: model.profiles.first?.id, enabled: true)
    }
}

extension FocusSchedule: Identifiable {}

struct ScheduleRow: View {
    @EnvironmentObject var model: LauncherModel
    let schedule: FocusSchedule
    let onEdit: () -> Void

    var body: some View {
        Card(padding: 14) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9).fill(schedule.enabled ? Theme.accentSoft : Color.white.opacity(0.05))
                    Image(systemName: "clock").foregroundStyle(schedule.enabled ? Theme.accent : Color.secondary)
                }
                .frame(width: 38, height: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text(schedule.name).font(.system(size: 14, weight: .semibold))
                    Text("\(FocusSchedule.describeDays(schedule.days)) · \(FocusSchedule.describeTime(schedule.start)) to \(FocusSchedule.describeTime(schedule.end)) · \(profileName)")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Edit", action: onEdit).controlSize(.small)
                Toggle("", isOn: Binding(get: { schedule.enabled }, set: { on in
                    var list = model.schedules
                    if let i = list.firstIndex(where: { $0.id == schedule.id }) { list[i].enabled = on }
                    model.saveSchedules(list)
                }))
                .toggleStyle(.switch).labelsHidden()
            }
        }
    }

    var profileName: String {
        schedule.profile.flatMap { id in model.profiles.first { $0.id == id }?.name } ?? "Whole screen"
    }
}

struct ScheduleEditor: View {
    @EnvironmentObject var model: LauncherModel
    @Environment(\.dismiss) var dismiss
    @StateObject private var box: Box<FocusSchedule>
    @StateObject private var startDate = Box(Date())
    @StateObject private var endDate = Box(Date())

    init(schedule: FocusSchedule) { _box = StateObject(wrappedValue: Box(schedule)) }
    var schedule: FocusSchedule {
        get { box.value }
        nonmutating set { box.value = newValue }
    }

    var isNew: Bool { !model.schedules.contains { $0.id == schedule.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(isNew ? "New schedule" : "Edit schedule").font(.system(size: 18, weight: .semibold))
            VStack(alignment: .leading, spacing: 6) {
                Text("Name").font(.system(size: 12, weight: .medium))
                TextField("Morning focus", text: $box.value.name).textFieldStyle(.roundedBorder)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Days").font(.system(size: 12, weight: .medium))
                HStack(spacing: 6) {
                    ForEach([2, 3, 4, 5, 6, 7, 1], id: \.self) { d in
                        let on = schedule.days.contains(d)
                        Button {
                            if on { schedule.days.removeAll { $0 == d } } else { schedule.days.append(d); schedule.days.sort() }
                        } label: {
                            Text(["S", "M", "T", "W", "T", "F", "S"][d - 1])
                                .font(.system(size: 12.5, weight: .semibold))
                                .frame(width: 32, height: 32)
                                .background(Circle().fill(on ? Theme.accent : Color.white.opacity(0.07)))
                                .foregroundStyle(on ? Color.black.opacity(0.85) : Color.primary)
                        }
                        .buttonStyle(.plain)
                        .help(Calendar.current.weekdaySymbols[d - 1])
                    }
                    Spacer()
                    Button("Weekdays") { schedule.days = [2, 3, 4, 5, 6] }.controlSize(.small)
                    Button("Every day") { schedule.days = [1, 2, 3, 4, 5, 6, 7] }.controlSize(.small)
                }
            }
            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Starts").font(.system(size: 12, weight: .medium))
                    DatePicker("", selection: $startDate.value, displayedComponents: .hourAndMinute).labelsHidden()
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Ends").font(.system(size: 12, weight: .medium))
                    DatePicker("", selection: $endDate.value, displayedComponents: .hourAndMinute).labelsHidden()
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Lock").font(.system(size: 12, weight: .medium))
                    Picker("", selection: $box.value.profile) {
                        Text("Whole screen").tag(String?.none)
                        ForEach(model.profiles, id: \.id) { p in Text(p.name).tag(String?.some(p.id)) }
                    }
                    .labelsHidden().frame(width: 180)
                }
            }
            if model.profiles.isEmpty {
                Text("To lock only some apps or block distractions on a schedule, set it up on the Focus page and save it as a profile first.")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            if schedule.end <= schedule.start && schedule.problem == nil {
                Text("Ends the next day, after \(LauncherModel.span(schedule.length)).").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            if let p = schedule.problem {
                Label(p, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Theme.amber)
            }
            HStack {
                if !isNew {
                    Button("Delete", role: .destructive) {
                        if model.saveSchedules(model.schedules.filter { $0.id != schedule.id }) { dismiss() }
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    var list = model.schedules
                    list.removeAll { $0.id == schedule.id }
                    list.append(schedule)
                    if model.saveSchedules(list) { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(schedule.problem != nil || schedule.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 560)
        .onAppear {
            startDate.value = date(minutes: schedule.start)
            endDate.value = date(minutes: schedule.end)
        }
        .onChange(of: startDate.value) { _, d in schedule.start = minutes(d) }
        .onChange(of: endDate.value) { _, d in schedule.end = minutes(d) }
    }

    func date(minutes: Int) -> Date {
        Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
    }
    func minutes(_ d: Date) -> Int {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }
}

struct EmptyState: View {
    let symbol: String
    let title: String
    let text: String
    var body: some View {
        Card {
            HStack(spacing: 16) {
                Image(systemName: symbol).font(.system(size: 28)).foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    Text(text).font(.system(size: 12.5)).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 8)
        }
    }
}

extension FocusProfile: Identifiable {}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

// MARK: - History

struct HistoryPage: View {
    @EnvironmentObject var model: LauncherModel

    var body: some View {
        let s = model.summary
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader(title: "History", subtitle: "Your focus time. Pomodoro breaks don't count.")
                HStack(spacing: 14) {
                    StatCard(title: "Today", value: FocusLockCore.describeSpan(s.todaySeconds), symbol: "sun.max")
                    StatCard(title: "Last 7 days", value: FocusLockCore.describeSpan(s.weekSeconds), symbol: "calendar")
                    StatCard(title: "Streak", value: "\(s.streakDays) day\(s.streakDays == 1 ? "" : "s")", symbol: "flame")
                    StatCard(title: "Ran to the end", value: s.sessions == 0 ? "–" : "\(Int((Double(s.completed) / Double(s.sessions) * 100).rounded()))%", symbol: "checkmark.circle")
                }
                Card {
                    SectionLabel("Last 7 days")
                    WeekChart(perDay: s.perDay, now: model.now)
                        .frame(height: 160)
                }
                Card {
                    SectionLabel("Sessions")
                    if model.history.isEmpty {
                        Text("Nothing yet. Finished locks show up here.").font(.system(size: 12.5)).foregroundStyle(.secondary)
                    }
                    ForEach(Array(model.history.suffix(30).reversed().enumerated()), id: \.offset) { i, e in
                        if i > 0 { Divider().opacity(0.5) }
                        HistoryRow(entry: e)
                    }
                }
            }
            .padding(.horizontal, 28).padding(.top, 38).padding(.bottom, 24)
        }
    }
}

struct StatCard: View {
    let title: String
    let value: String
    let symbol: String
    var body: some View {
        Card(padding: 14) {
            Label(title, systemImage: symbol).font(.system(size: 11.5)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 20, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }
    }
}

struct WeekChart: View {
    let perDay: [Double]
    let now: Date
    var body: some View {
        let cal = Calendar.current
        let days: [(String, Double, Bool)] = (0..<7).map { i in
            let d = cal.date(byAdding: .day, value: i - 6, to: now) ?? now
            let f = DateFormatter(); f.dateFormat = "EEE"
            return (f.string(from: d), perDay[i] / 60, i == 6)
        }
        Chart {
            ForEach(Array(days.enumerated()), id: \.offset) { _, d in
                BarMark(x: .value("Day", d.0), y: .value("Minutes", d.1))
                    .foregroundStyle(d.2 ? Theme.accent : Theme.accent.opacity(0.45))
                    .cornerRadius(5)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { v in
                AxisGridLine().foregroundStyle(Color.white.opacity(0.06))
                AxisValueLabel { if let m = v.as(Double.self) { Text(m >= 60 ? "\(Int(m / 60))h" : "\(Int(m))m") } }
            }
        }
    }
}

struct HistoryRow: View {
    let entry: HistoryEntry
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(color).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.label ?? kindName).font(.system(size: 13, weight: .medium))
                Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            Spacer()
            Text(FocusLockCore.describeSpan(entry.focusSeconds)).font(.system(size: 13, weight: .medium)).monospacedDigit()
        }
        .padding(.vertical, 2)
    }

    var kindName: String {
        switch entry.kind { case "pomodoro": return "Pomodoro"; case "until": return "Until"; case "schedule": return "Scheduled"; default: return "Timer" }
    }
    var detail: String {
        let f = DateFormatter(); f.dateFormat = "EEE MMM d, h:mm a"
        var s = f.string(from: Date(timeIntervalSince1970: entry.start)) + " · " + outcome
        if entry.attempts > 0 { s += " · \(entry.attempts) blocked" }
        return s
    }
    var outcome: String {
        switch entry.outcome { case .completed: return "completed"; case .code: return "ended with the code"; case .text: return "ended by text"; case .pass: return "ended with a pass" }
    }
    var icon: String {
        switch entry.outcome { case .completed: return "checkmark.circle.fill"; case .pass: return "ticket"; default: return "lock.open" }
    }
    var color: Color { entry.outcome == .completed ? Theme.green : Theme.amber }
}

// MARK: - Settings

struct SettingsPage: View {
    @EnvironmentObject var model: LauncherModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader(title: "Settings", subtitle: nil)
                codeCard
                passesCard
                blockerCard
                Card {
                    SectionLabel("Permissions")
                    PermissionRow(title: "Accessibility", detail: "Takes other apps out of full screen during app and block modes.",
                                  ok: model.accessibilityTrusted, action: "Allow…") { LauncherModel.requestAccessibility() }
                    PermissionRow(title: "Text unlock", detail: model.textUnlockOn
                                  ? "On. Needs Full Disk Access for FocusLock to read Messages."
                                  : "Off. Run focuslock textphrase to set a phrase.",
                                  ok: model.textUnlockOn, action: "Full Disk Access…") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                    }
                }
                Card {
                    SectionLabel("More")
                    Toggle("Check for updates automatically", isOn: Binding(get: { UpdateChecker.automatic },
                                                                           set: { UpdateChecker.automatic = $0; model.objectWillChange.send() }))
                    Toggle("Show in the menu bar", isOn: Binding(get: { LauncherMenuBar.enabled },
                                                                 set: { LauncherController.shared?.setMenuBarEnabled($0); model.objectWillChange.send() }))
                        .help("Start your next lock from the menu bar, and see the time left during a lock. FocusLock stays in the menu bar when this window is closed, and opens there at login.")
                    HStack {
                        Button("Check for updates now") { model.checkForUpdates() }
                        Button("Open hooks folder") {
                            try? FileManager.default.createDirectory(at: hooksDir, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(hooksDir)
                        }
                        .help("Put executable scripts named start and end here to run them when a lock starts and ends.")
                        Spacer()
                        Text("Version \(UpdateChecker.currentVersion)").font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 28).padding(.top, 38).padding(.bottom, 24)
        }
    }

    var codeCard: some View {
        Card {
            SectionLabel("Emergency code")
            Text("Give this 40-digit code to someone you trust, and don't keep a copy yourself. If they text it to you, or you type it on the lock screen, the lock ends.")
                .font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .center) {
                Group {
                    if CodeCustody.sessionActive {
                        Text("Hidden while a lock is running").foregroundStyle(.secondary)
                    } else if let code = model.savedCode {
                        if model.codeVisible {
                            Text(LauncherModel.formatCode(code)).textSelection(.enabled)
                        } else {
                            Text("•••••  •••••  •••••  •••••\n•••••  •••••  •••••  •••••").foregroundStyle(.secondary)
                        }
                    } else {
                        Text("No code saved").foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 17, weight: .medium, design: .monospaced))
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    HStack {
                        Button(model.codeVisible ? "Hide" : "Show") { model.codeVisible.toggle() }
                            .disabled(model.savedCode == nil || CodeCustody.sessionActive)
                        Button(model.codeCopied ? "Copied" : "Copy") { model.copyCode() }
                            .disabled(model.savedCode == nil || CodeCustody.sessionActive)
                    }
                    Button("New code…") { model.confirmNewCode() }.disabled(CodeCustody.sessionActive)
                }
            }
        }
    }

    var passesCard: some View {
        Card {
            SectionLabel("Emergency passes")
            Text("A pass ends a lock without the code, a few times a week. Lowering the number takes effect now; raising it takes a week, so it can't be raised to get out of a lock.")
                .font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            let eff = model.passes.effective(at: model.now)
            HStack(spacing: 8) {
                ForEach(0...PassPolicy.maxPerWeek, id: \.self) { n in
                    Chip(title: n == 0 ? "Off" : "\(n) a week", selected: (model.passes.pending?.count ?? eff.perWeek) == n) {
                        model.setPasses(n)
                    }
                }
                Spacer()
            }
            if let pend = model.passes.pending {
                let f = { () -> DateFormatter in let f = DateFormatter(); f.dateFormat = "EEEE MMM d"; return f }()
                Text("\(pend.count) a week from \(f.string(from: Date(timeIntervalSince1970: pend.from))). Until then, \(eff.perWeek == 0 ? "no passes" : "\(eff.perWeek) a week").")
                    .font(.system(size: 12)).foregroundStyle(Theme.amber)
            } else if let d = PassStore.describe(model.passes, now: model.now) {
                Text(d).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
    }

    var blockerCard: some View {
        Card {
            SectionLabel("Website blocker")
            Text("Blocks the websites in a block-mode lock in every browser and app, not only in Safari, Chrome, Arc, Brave, Edge and Vivaldi. It runs as a small system helper and needs your password once to install.")
                .font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                switch model.netStatus {
                case .installed:
                    Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.green)
                    Spacer()
                    Button("Remove…") { model.removeBlocker() }
                case .needsUpdate:
                    Label("Update available", systemImage: "arrow.down.circle.fill").foregroundStyle(Theme.amber)
                    Spacer()
                    Button("Update…") { model.installBlocker() }.buttonStyle(.borderedProminent)
                case .notInstalled:
                    Label("Not installed", systemImage: "circle.dashed").foregroundStyle(.secondary)
                    Spacer()
                    Button("Install…") { model.installBlocker() }.buttonStyle(.borderedProminent)
                }
            }
            .font(.system(size: 13))
        }
    }
}

struct PermissionRow: View {
    let title: String
    let detail: String
    let ok: Bool
    let action: String
    let onAction: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle").foregroundStyle(ok ? Theme.green : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            Spacer()
            if !ok { Button(action, action: onAction).controlSize(.small) }
        }
    }
}
