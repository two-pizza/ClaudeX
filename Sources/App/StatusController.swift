import Cocoa
import ServiceManagement
#if canImport(WidgetKit)
import WidgetKit
#endif

final class StatusController: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let panel = UsageMenuView()
    private var timer: Timer?
    private var appearanceObservation: NSKeyValueObservation?
    /// What the status button shows now. Setting any button property makes
    /// AppKit redraw the status item's replicas, which reports an
    /// effectiveAppearance change again; applying only real changes breaks
    /// that loop (1.2.3 spun a whole core in it).
    private var shownButton: ButtonState?
    private var clockChangeObserver: NSObjectProtocol?

    private let coordinator = RefreshCoordinator(
        cachedPayload: SharedStore.read(),
        fetchers: ["claude": ClaudeProvider.fetch, "codex": CodexProvider.fetch], log: Log.write)
    private var intervalSummaryItem: NSMenuItem?
    private var availableUpdateItem: NSMenuItem?
    private var updateTimer: Timer?
    private let updateMemory = UpdateMemory(defaults: .standard)
    /// Settings that make sense only with Codex; it may be installed later.
    private var codexOnlyItems: [NSMenuItem] = []
    private lazy var updateChecker: UpdateChecker = {
        let version = currentVersion
        let checker = UpdateChecker { completion in UpdateCheck.fetch(current: version, completion: completion) }
        checker.onResult = { [weak self] in self?.showUpdateResult($0) }
        checker.present = { [weak self] outcome, done in
            self?.presentUpdateResult(outcome)
            done()
        }
        return checker
    }()

    private enum Defaults {
        static let interval = "refreshIntervalSeconds"
        static let compact  = "compactStatusBar"
        static let codex    = "showCodex"
        static let menuBarWindow = "menuBarWindow"
        static let ringSource = "ringSource"
        static let ignored = "ignoredModelWindows"
    }

    private var refreshInterval: TimeInterval {
        let stored = UserDefaults.standard.double(forKey: Defaults.interval)
        return stored.isFinite && stored > 0 ? stored : 120
    }
    private var isCompact: Bool { UserDefaults.standard.bool(forKey: Defaults.compact) }
    private var menuBarWindow: MenuBarWindow {
        UserDefaults.standard.string(forKey: Defaults.menuBarWindow).flatMap(MenuBarWindow.init) ?? .mostUsed
    }
    private var ringSource: RingSource {
        UserDefaults.standard.string(forKey: Defaults.ringSource).flatMap(RingSource.init) ?? .all
    }
    /// Model windows taken out of the menu bar, one key per window and
    /// cycle. Reading never writes: a key that no longer matches simply has
    /// no effect, and pruneIgnoredWindows drops it after a fresh answer.
    private var ignoredWindows: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: Defaults.ignored) ?? [])
    }
    private func setIgnoredWindows(_ keys: Set<String>) {
        UserDefaults.standard.set(keys.sorted(), forKey: Defaults.ignored)
    }
    private func pruneIgnoredWindows(freshAnswer provider: ProviderUsage) {
        let stored = ignoredWindows
        guard !stored.isEmpty else { return }
        let kept = IgnoredWindows.prune(stored, freshAnswer: provider)
        if kept != stored { setIgnoredWindows(kept) }
    }
    private static let ignoreItemTag = 7301
    private var showCodex: Bool {
        guard CodexProvider.isInstalled else { return false }
        return UserDefaults.standard.object(forKey: Defaults.codex) as? Bool ?? true
    }

    private var snapshot: CombinedSnapshot { coordinator.snapshot }
    private var errors: [String: String] { coordinator.errors }

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        coordinator.onChange = { [weak self] in
            self?.updateStatusButton()
            self?.updatePanel()
            self?.restartTimer()
        }
        coordinator.onProviderSuccess = { [weak self] _, usage in
            self?.pruneIgnoredWindows(freshAnswer: usage)
        }
        coordinator.onSnapshotChange = { [weak self] in self?.publishToWidget() }
        statusItem.button?.imagePosition = .imageLeading
        statusItem.menu = buildMenu()
        statusItem.menu?.delegate = self

        // The ring is drawn for the current theme - redraw when it changes.
        // The observer fires on every replica redraw too, so compare the
        // resolved light/dark theme before doing anything.
        appearanceObservation = statusItem.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.updateStatusButton() }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(refreshAfterWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        clockChangeObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemClockDidChange, object: nil, queue: .main) { [weak self] _ in
                self?.refresh(.clockChange)
            }

        updateStatusButton()
        refresh(.launch)
        publishToWidget()
        restartTimer()

        // Quiet daily check; the hourly tick decides whether a day has passed since
        // GitHub last answered, so a failed check is repeated within the hour.
        checkForUpdatesIfDue()
        let updateTimer = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in
            self?.checkForUpdatesIfDue()
        }
        updateTimer.tolerance = 300
        RunLoop.main.add(updateTimer, forMode: .common)
        self.updateTimer = updateTimer
    }

    private func restartTimer() {
        timer?.invalidate()
        timer = nil
        guard let next = coordinator.nextRefreshAt else { return }
        let delay = max(0.1, next.timeIntervalSinceNow)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            self?.refresh(.timer)
        }
        timer.tolerance = min(5, delay * 0.05)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    // MARK: Data

    private func refresh(_ trigger: RefreshTrigger) {
        coordinator.refresh(trigger: trigger, interval: refreshInterval, showCodex: showCodex)
    }

    @objc private func refreshAfterWake() { refresh(.wake) }

    /// Hands the fresh numbers to the widget. No-op in builds without the
    /// App Group entitlement, so the ad-hoc build keeps working unchanged.
    private func publishToWidget() {
        guard SharedStore.write(snapshot: snapshot, errors: errors) else { return }
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }

    // MARK: Status bar

    private struct ButtonState: Equatable {
        var percent: Double?   // nil: no data yet, gray empty ring
        var level: UsageLevel
        var title: String
        var toolTip: String
        var appearance: NSAppearance.Name?
    }

    private func updateStatusButton() {
        guard let button = statusItem.button else { return }

        let snapshot = self.snapshot
        let appearance = button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
        let details = statusDetails
        let state: ButtonState
        if snapshot.providers.isEmpty {
            state = ButtonState(percent: nil, level: .normal, title: errors.isEmpty ? "" : " —",
                                toolTip: details, appearance: appearance)
        } else {
            let summary = MenuBarSummary.make(snapshot: coordinator.menuBarSnapshot, mode: menuBarWindow,
                                             ring: ringSource, ignored: ignoredWindows)
            state = ButtonState(percent: summary.ringPercent, level: summary.ringLevel,
                                title: isCompact ? "" : " " + summary.parts.joined(separator: " · "),
                                toolTip: summary.toolTip + (details.isEmpty ? "" : "\n" + details),
                                appearance: appearance)
        }

        let previous = shownButton
        guard state != previous else { return }
        shownButton = state

        if state.percent != previous?.percent || state.level != previous?.level
            || state.appearance != previous?.appearance || previous == nil {
            if let percent = state.percent {
                button.image = Self.ringImage(percent: percent, color: UsageMenuView.color(for: state.level),
                                              tintTrack: state.level > UsageLevel(percent: percent))
            } else {
                button.image = Self.ringImage(percent: 0, color: .tertiaryLabelColor)
            }
        }
        if previous == nil {
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        }
        if state.title != previous?.title { button.title = state.title }
        if state.toolTip != previous?.toolTip { button.toolTip = state.toolTip }
    }

    private var statusDetails: String {
        let statuses = coordinator.statuses
        return RefreshCoordinator.providerIDs.compactMap { id in
            let message = statuses[id]?.text(now: Date()) ?? errors[id]
            return message.map { "\(id.capitalized): \($0)" }
        }.joined(separator: "\n")
    }

    /// Ring indicator: gray track plus a clockwise arc from 12 o'clock.
    /// tintTrack: the colour warns about a window that is not shown; the track
    /// takes it too, so the warning is visible while the arc is short or empty.
    private static func ringImage(percent: Double, color: NSColor, tintTrack: Bool = false) -> NSImage {
        let side: CGFloat = 15
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let lineWidth: CGFloat = 2.4
            let center = NSPoint(x: rect.midX, y: rect.midY)
            let radius = (side - lineWidth) / 2 - 0.5

            let track = NSBezierPath()
            track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
            track.lineWidth = lineWidth
            (tintTrack ? color.withAlphaComponent(0.35) : .quaternaryLabelColor).setStroke()
            track.stroke()

            let fraction = max(0, min(percent, 100)) / 100
            if fraction > 0 {
                let arc = NSBezierPath()
                arc.appendArc(withCenter: center, radius: radius,
                              startAngle: 90, endAngle: 90 - 360 * fraction, clockwise: true)
                arc.lineWidth = lineWidth
                arc.lineCapStyle = .round
                color.setStroke()
                arc.stroke()
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    // MARK: Menu

    private enum ItemTitle {
        static let compact = "Compact (ring only)"
        static let codex   = "Show Codex usage"
        static let login   = "Launch at login"
        static let every   = "Refresh every"
        static let update  = "Check for Updates…"
        static let shows   = "Menu bar shows"
        static let ring    = "Ring"
    }

    private static let windowChoices: [(String, MenuBarWindow)] = [
        ("Most used window", .mostUsed), ("Session when available", .sessionPreferred)]
    private static let ringChoices: [(String, RingSource)] = [
        ("All providers", .all), ("Claude", .claude), ("Codex", .codex)]

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()

        let panelItem = NSMenuItem()
        panelItem.view = panel
        menu.addItem(panelItem)
        menu.addItem(.separator())

        let refreshItem = NSMenuItem(title: "Refresh now", action: #selector(refreshFromMenu),
                                     keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        // Shown only while a newer release is out; the Settings item stays.
        let availableItem = NSMenuItem(title: "", action: #selector(checkForUpdatesFromMenu),
                                       keyEquivalent: "")
        availableItem.target = self
        availableItem.isHidden = true
        menu.addItem(availableItem)
        self.availableUpdateItem = availableItem
        if let version = updateMemory.availableVersion(current: currentVersion) { showAvailableUpdate(version) }

        // Everything that is set once lives one level down, so the menu
        // itself stays at the numbers plus three items.
        let settings = NSMenu()
        let settingsItem = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
        settingsItem.submenu = settings
        menu.addItem(settingsItem)

        let intervalItem = NSMenuItem(title: ItemTitle.every, action: nil, keyEquivalent: "")
        let intervalMenu = NSMenu()
        for (title, seconds) in [("1 minute", 60.0), ("2 minutes", 120.0),
                                 ("5 minutes", 300.0), ("15 minutes", 900.0)] {
            let item = NSMenuItem(title: title, action: #selector(setInterval(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = seconds
            item.state = refreshInterval == seconds ? .on : .off
            intervalMenu.addItem(item)
        }
        intervalMenu.addItem(.separator())
        let summary = NSMenuItem(title: RefreshCoordinator.intervalSummary(
            selected: refreshInterval, showCodex: showCodex), action: nil, keyEquivalent: "")
        intervalMenu.addItem(summary)
        intervalSummaryItem = summary
        intervalItem.submenu = intervalMenu
        settings.addItem(intervalItem)

        let showsItem = NSMenuItem(title: ItemTitle.shows, action: nil, keyEquivalent: "")
        let showsMenu = NSMenu()
        for (title, mode) in Self.windowChoices {
            let item = NSMenuItem(title: title, action: #selector(setMenuBarWindow(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            showsMenu.addItem(item)
        }
        showsItem.submenu = showsMenu
        settings.addItem(showsItem)

        let ringItem = NSMenuItem(title: ItemTitle.ring, action: nil, keyEquivalent: "")
        let ringMenu = NSMenu()
        for (title, source) in Self.ringChoices {
            let item = NSMenuItem(title: title, action: #selector(setRingSource(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = source.rawValue
            ringMenu.addItem(item)
        }
        ringItem.submenu = ringMenu
        settings.addItem(ringItem)

        let compactItem = NSMenuItem(title: ItemTitle.compact,
                                     action: #selector(toggleCompact), keyEquivalent: "")
        compactItem.target = self
        settings.addItem(compactItem)

        let codexItem = NSMenuItem(title: ItemTitle.codex,
                                   action: #selector(toggleCodex), keyEquivalent: "")
        codexItem.target = self
        settings.addItem(codexItem)
        codexOnlyItems = [ringItem, codexItem]

        let loginItem = NSMenuItem(title: ItemTitle.login,
                                   action: #selector(toggleLoginItem), keyEquivalent: "")
        loginItem.target = self
        settings.addItem(loginItem)

        settings.addItem(.separator())

        let updateItem = NSMenuItem(title: ItemTitle.update,
                                    action: #selector(checkForUpdatesFromMenu), keyEquivalent: "")
        updateItem.target = self
        settings.addItem(updateItem)

        let siteItem = NSMenuItem(title: "Open claude.ai usage settings",
                                  action: #selector(openSettings), keyEquivalent: "")
        siteItem.target = self
        settings.addItem(siteItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)),
                                  keyEquivalent: "q")
        menu.addItem(quitItem)

        return menu
    }

    /// The only place the menu's structure may change before it shows
    /// (NSMenu.h forbids it in menuWillOpen).
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusItem.menu else { return }
        updateIgnoreItems(in: menu)
        let codexInstalled = CodexProvider.isInstalled
        codexOnlyItems.forEach { $0.isHidden = !codexInstalled }
    }

    func menuWillOpen(_ menu: NSMenu) {
        updatePanel()
        refresh(.menu)
        intervalSummaryItem?.title = RefreshCoordinator.intervalSummary(
            selected: refreshInterval, showCodex: showCodex)
        let settingsItems = menu.items.compactMap(\.submenu).flatMap(\.items)
        for item in settingsItems {
            switch item.title {
            case ItemTitle.compact: item.state = isCompact ? .on : .off
            case ItemTitle.codex:   item.state = showCodex ? .on : .off
            case ItemTitle.login:   item.state = SMAppService.mainApp.status == .enabled ? .on : .off
            case ItemTitle.shows:
                item.submenu?.items.forEach {
                    $0.state = ($0.representedObject as? String) == menuBarWindow.rawValue ? .on : .off
                }
            case ItemTitle.ring:
                item.submenu?.items.forEach {
                    $0.state = ($0.representedObject as? String) == ringSource.rawValue ? .on : .off
                }
            case ItemTitle.every:
                item.submenu?.items.forEach {
                    $0.state = ($0.representedObject as? Double) == refreshInterval ? .on : .off
                }
            default: break
            }
        }
    }

    private func updatePanel() {
        panel.render(snapshot: snapshot, errors: errors, statuses: coordinator.statuses,
                     ignored: ignoredWindows)
    }

    /// Items right under the panel. A provider at a shared limit gets one
    /// that takes it out of the ring ("Ignore Codex until reset"), offered
    /// only while another provider stays in the ring. Each model window at
    /// its limit gets "Ignore Fable until reset". Chosen ones read "Stop ignoring ...".
    private func updateIgnoreItems(in menu: NSMenu) {
        menu.items.filter { $0.tag == Self.ignoreItemTag }.forEach(menu.removeItem)
        let ignored = ignoredWindows
        var index = 1   // panelItem is always first in the root menu
        for provider in snapshot.providers {
            // A provider at a shared limit: one item takes it out of the ring.
            let blocked = provider.rows.filter(\.isExhaustedSharedWindow)
            let blockedKeys = blocked.compactMap { IgnoredWindows.key(provider: provider.id, row: $0) }
            let isOut = provider.isLeftOutOfRing(ignored)
            if !blockedKeys.isEmpty,
               isOut || snapshot.canLeaveRing(provider.id, mode: menuBarWindow, ignored: ignored) {
                let title = isOut ? "Stop ignoring \(provider.title)" : "Ignore \(provider.title) until reset"
                let item = NSMenuItem(title: title, action: #selector(toggleIgnored(_:)), keyEquivalent: "")
                item.target = self
                item.tag = Self.ignoreItemTag
                item.representedObject = IgnoreAction(provider: provider.id, keys: blockedKeys,
                                                      ignore: !isOut, wholeProvider: true)
                menu.insertItem(item, at: index)
                index += 1
            }
            for row in provider.rows where row.isExhaustedModelWindow {
                guard let key = IgnoredWindows.key(provider: provider.id, row: row) else { continue }
                let isIgnored = provider.isIgnored(row, ignored)
                // Two exhausted windows of one model read the same; name the window.
                let twin = provider.rows.filter { $0.title == row.title && $0.isExhaustedModelWindow }.count > 1
                let name = twin ? "\(row.title) (\(row.isSession ? "session" : "weekly"))" : row.title
                let title = isIgnored ? "Stop ignoring \(name)" : "Ignore \(name) until reset"
                let item = NSMenuItem(title: title, action: #selector(toggleIgnored(_:)), keyEquivalent: "")
                item.target = self
                item.tag = Self.ignoreItemTag
                item.representedObject = IgnoreAction(provider: provider.id, keys: [key],
                                                      ignore: !isIgnored, wholeProvider: false)
                menu.insertItem(item, at: index)
                index += 1
            }
        }
    }

    // MARK: Actions

    @objc private func refreshFromMenu() {
        refresh(.manual)
    }

    @objc private func setInterval(_ sender: NSMenuItem) {
        guard let seconds = sender.representedObject as? Double else { return }
        UserDefaults.standard.set(seconds, forKey: Defaults.interval)
        refresh(.settings)
    }

    @objc private func setMenuBarWindow(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, MenuBarWindow(rawValue: raw) != nil else { return }
        UserDefaults.standard.set(raw, forKey: Defaults.menuBarWindow)
        updateStatusButton()   // no fetch: the snapshot already has every window
    }

    @objc private func setRingSource(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, RingSource(rawValue: raw) != nil else { return }
        UserDefaults.standard.set(raw, forKey: Defaults.ringSource)
        updateStatusButton()
    }

    private final class IgnoreAction: NSObject {
        let provider: String, keys: [String], ignore: Bool, wholeProvider: Bool
        init(provider: String, keys: [String], ignore: Bool, wholeProvider: Bool) {
            self.provider = provider; self.keys = keys; self.ignore = ignore
            self.wholeProvider = wholeProvider
        }
    }

    /// The menu may have been built from older numbers: act only if the
    /// window named by the item is still at its limit in the same cycle.
    @objc private func toggleIgnored(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? IgnoreAction,
              let provider = snapshot.providers.first(where: { $0.id == action.provider })
        else { return }
        // Every window the item named must still be at its limit in that cycle.
        let rows = action.keys.compactMap { key in
            provider.rows.first { IgnoredWindows.matches(key, provider: action.provider, row: $0) }
        }
        guard action.ignore ? rows.count == action.keys.count : !rows.isEmpty else { return }
        var ignored = ignoredWindows
        if action.ignore && action.wholeProvider {
            // Another shared window may have hit its limit while the menu was
            // open: take every one at its limit now, or the provider stays in.
            ignored.formUnion(provider.rows.filter(\.isExhaustedSharedWindow)
                .compactMap { IgnoredWindows.key(provider: action.provider, row: $0) })
        } else if action.ignore {
            ignored.formUnion(action.keys)
        } else {
            ignored = ignored.filter { key in
                !rows.contains { IgnoredWindows.matches(key, provider: action.provider, row: $0) }
            }
        }
        setIgnoredWindows(ignored)
        updateStatusButton()   // no fetch: only the choice of window changed
        updatePanel()
    }

    @objc private func toggleCompact() {
        UserDefaults.standard.set(!isCompact, forKey: Defaults.compact)
        updateStatusButton()
    }

    @objc private func toggleCodex() {
        UserDefaults.standard.set(!showCodex, forKey: Defaults.codex)
        refresh(.visibility)
    }

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not change the login item"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    @objc private func openSettings() {
        NSWorkspace.shared.open(URL(string: "https://claude.ai/settings/usage")!)
    }

    // MARK: Updates

    private var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// The Xcode build embeds the widget; the release zip does not.
    private var includesWidget: Bool {
        guard let plugIns = Bundle.main.builtInPlugInsURL else { return false }
        return FileManager.default.fileExists(
            atPath: plugIns.appendingPathComponent("ClaudeXWidget.appex").path)
    }

    private func checkForUpdatesIfDue() {
        guard updateMemory.isDue(at: Date()) else { return }
        updateChecker.check(manual: false)
    }

    @objc private func checkForUpdatesFromMenu() {
        updateChecker.check(manual: true)
    }

    /// A newer release gets its own top-level item; a failed check leaves
    /// the menu as it was.
    private func showUpdateResult(_ outcome: UpdateCheck.Outcome) {
        updateMemory.record(outcome, at: Date())
        switch outcome {
        case .available(let release): showAvailableUpdate(release.version)
        case .upToDate: availableUpdateItem?.isHidden = true
        case .failed(let reason): Log.write("update check: \(reason)")
        }
    }

    private func showAvailableUpdate(_ version: String) {
        availableUpdateItem?.title = "Update Available: \(version)…"
        availableUpdateItem?.isHidden = false
    }

    private func presentUpdateResult(_ outcome: UpdateCheck.Outcome) {
        let alert = NSAlert()
        var openOnConfirm: URL?
        switch outcome {
        case .available(let release):
            alert.messageText = "ClaudeX \(release.version) is available"
            if includesWidget {
                alert.informativeText = "You have \(currentVersion). This copy includes the "
                    + "desktop widget, and the download is the menu bar app only - rebuild from "
                    + "source to keep the widget."
                alert.addButton(withTitle: "Open Release Page")
                openOnConfirm = release.pageURL
            } else {
                alert.informativeText = "You have \(currentVersion). Download the zip, "
                    + "unzip it and replace ClaudeX in Applications."
                alert.addButton(withTitle: "Download")
                openOnConfirm = release.downloadURL ?? release.pageURL
            }
            alert.addButton(withTitle: "Later")
        case .upToDate(let current):
            alert.messageText = "You're up to date"
            alert.informativeText = "ClaudeX \(current) is the latest version."
        case .failed(let reason):
            alert.messageText = "Could not check for updates"
            alert.informativeText = reason
        }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn, let url = openOnConfirm {
            NSWorkspace.shared.open(url)
        }
    }
}
