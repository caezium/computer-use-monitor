import AppKit
import Foundation
import Darwin
import SQLite3

struct AccessEvent: Codable {
    let id: String
    let appKey: String
    let appName: String
    var icon: NSImage? = nil
    let action: String
    let source: String
    let thread: String
    let started: Date
    var ended: Date?
    var success: Bool?
    var blocked = false
    var interrupted = false
    var origin: ActivityOrigin = .integration
    var detail = ""
    var sourcePID: Int32?
    var threadTitle: String?
    var threadLink: String?
    var stepID: String?
    var stepTitle: String?
    var narration: String?
    // A process-local privacy flag; intentionally not part of CodingKeys.
    var historyIsMemoryOnly = false

    var canStop: Bool { origin == .integration && !appKey.isEmpty && appKey != "App inventory" }

    enum CodingKeys: String, CodingKey {
        case id, appKey, appName, action, source, thread, started, ended, success, blocked, interrupted
        case origin, detail, sourcePID, threadTitle, threadLink, stepID, stepTitle, narration
    }
}

final class AccessBar: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var status: NSStatusItem!
    private let menu = NSMenu()
    private var events: [AccessEvent] = []
    private var clients = Set<String>()
    private let threadResolver: ThreadResolver
    private let activityIndicator = StatusActivityIndicator()
    private let defaults: UserDefaults
    private var paused: Bool
    private var blocked: Set<String>
    private var server: ControlServer?
    private var menuOpen = false
    private var lastMenuSignature = ""
    private var timer: Timer?
    private var activityWindow: ActivityWindowController?
    private var settingsWindow: SettingsWindowController?
    private var pairedDevices: PairedDevices?
    private var pairedDevicesError: String?
    private let settings: MonitorSettings
    private let historyDirectory: URL
    private var historyStore: HistoryStore?
    private var canSaveHistory: Bool {
        settings.saveHistory && !settings.historyErasePending && historyStore != nil
    }
    private var historyError: String?
    private let detection = ActivityDetection()
    private var lastPrune = Date.distantPast

    init(defaults: UserDefaults = .standard, threadResolver: ThreadResolver = ThreadResolver(),
         historyDirectory: URL = HistoryStore.directory) {
        self.historyDirectory = historyDirectory
        self.defaults = defaults
        self.threadResolver = threadResolver
        settings = MonitorSettings(defaults)
        paused = defaults.bool(forKey: "paused")
        blocked = Set(defaults.stringArray(forKey: "blockedApps") ?? [])
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installApplicationMenu()
        status = NSStatusBar.system.statusItem(withLength: StatusIcon.itemLength)
        status.button?.image = StatusIcon.cursor
        status.button?.imageScaling = .scaleNone
        status.menu = menu
        menu.delegate = self
        do {
            server = try ControlServer { [weak self] message in
                self?.handle(message) ?? ["allowed": false]
            }
        } catch {
            paused = true
            showError(error.localizedDescription)
        }
        loadHistory()
        do {
            let devices = try PairedDevices { [weak self] in self?.remoteStatus(command: $0) }
            pairedDevices = devices
            devices.onChange = { [weak self] in
                if self?.menuOpen == true { self?.rebuildMenu() }
            }
            devices.tick(menuOpen: false)
        } catch {
            pairedDevicesError = error.localizedDescription
        }
        detection.onEvent = { [weak self] in self?.recordObservation($0) }
        detection.onEnd = { [weak self] id, interrupted in self?.endObservation(id, interrupted: interrupted) }
        detection.configure(openAI: settings.detectOpenAI, input: settings.detectInput)
        rebuildMenu()
        refreshStatus()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.detection.checkProcesses()
            if let self, Date().timeIntervalSince(self.lastPrune) > 60 {
                self.trimHistory()
                self.detection.configure(openAI: self.settings.detectOpenAI, input: self.settings.detectInput)
            }
            self?.refreshStatus()
            self?.pairedDevices?.tick(menuOpen: self?.menuOpen == true)
            if self?.menuOpen == true { self?.refreshOpenMenu() }
        }
        if settings.openActivityOnLaunch { showActivity() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        for index in events.indices where events[index].ended == nil {
            events[index].ended = Date(); events[index].interrupted = true
            persist(events[index])
        }
    }

    private func loadHistory() {
        if settings.historyErasePending || !settings.saveHistory {
            // Retry before opening the database for display. The off case also
            // handles preferences from versions that did not track pending erases.
            settings.historyErasePending = true
            applyHistoryPreference()
            return
        }
        do {
            let store = try HistoryStore(directory: historyDirectory)
            events = try store.load()
            var icons: [String: NSImage] = [:]
            for index in events.indices where !events[index].appKey.isEmpty {
                let key = events[index].appKey
                let icon = icons[key] ?? identify(key).2
                events[index].icon = icon
                if let icon { icons[key] = icon }
            }
            // A saved open interval cannot be claimed active after the monitor has restarted.
            for index in events.indices where events[index].ended == nil {
                events[index].ended = Date(); events[index].interrupted = true
                try store.save(events[index])
            }
            historyStore = store
            trimHistory()
        } catch { historyError = error.localizedDescription }
    }

    private func persist(_ event: AccessEvent) {
        guard canSaveHistory, !event.historyIsMemoryOnly, let historyStore else { return }
        do { try historyStore.save(event); historyError = nil }
        catch { historyError = error.localizedDescription }
    }

    private func appendEvent(_ event: AccessEvent) {
        var event = event
        event.historyIsMemoryOnly = !canSaveHistory
        events.append(event)
        persist(event)
    }

    private func recordObservation(_ event: AccessEvent) {
        appendEvent(event); trimHistory(); refreshStatus()
        if menuOpen { rebuildMenu() }
    }

    private func endObservation(_ id: String, interrupted: Bool) {
        guard let index = events.lastIndex(where: { $0.id == id && $0.ended == nil }) else { return }
        events[index].ended = Date(); events[index].interrupted = interrupted
        persist(events[index]); refreshStatus()
        if menuOpen { rebuildMenu() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showActivity()
        return false
    }

    private func installApplicationMenu() {
        let root = NSMenu()
        let applicationItem = NSMenuItem()
        let applicationMenu = NSMenu(title: MonitorIdentity.name)
        let preferences = command("Settings…", #selector(showSettings)); preferences.keyEquivalent = ","
        applicationMenu.addItem(preferences)
        applicationMenu.addItem(.separator())
        applicationMenu.addItem(command("Quit \(MonitorIdentity.name)", #selector(quit)))
        applicationMenu.items.last?.keyEquivalent = "q"
        applicationItem.submenu = applicationMenu
        root.addItem(applicationItem)
        let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        let file = NSMenu(title: "File")
        let activity = command("Open Activity", #selector(showActivity)); activity.keyEquivalent = "o"
        file.addItem(activity)
        file.addItem(NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        fileItem.submenu = file; root.addItem(fileItem)
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "Edit")
        for (title, action, key) in [("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            edit.addItem(NSMenuItem(title: title, action: NSSelectorFromString(action), keyEquivalent: key))
        }
        editItem.submenu = edit; root.addItem(editItem)
        NSApp.mainMenu = root
    }

    @objc private func showActivity() {
        if activityWindow == nil {
            activityWindow = ActivityWindowController(
                onTogglePause: { [weak self] in self?.togglePause() },
                onToggleApp: { [weak self] key in self?.toggleAppKey(key) },
                onOpenThread: { [weak self] url in self?.openThreadURL(url) },
                onClear: { [weak self] in self?.confirmClearHistory() },
                onSettings: { [weak self] in self?.showSettings() })
        }
        activityWindow?.present()
        refreshActivityWindow()
    }

    private func refreshActivityWindow() {
        guard let activityWindow, activityWindow.window?.isVisible == true else { return }
        let items = events.map { event -> ActivityItem in
            let identity = event.ended == nil ? threadResolver.resolve(event.thread) : nil
            return ActivityItem(event: event,
                threadTitle: identity?.title ?? event.threadTitle ?? (event.thread.isEmpty ? "Thread unavailable" : "Thread \(event.thread.prefix(8))"),
                threadURL: identity?.url ?? event.threadLink.flatMap(URL.init(string:)))
        }
        activityWindow.update(items: items, paused: paused, blockedApps: blocked, sessions: clients.count,
                              historySummary: settings.historyErasePending ? "Erase pending · Not saving" :
                                (historyError == nil ? settings.historyDescription : "History error · See Settings"))
    }

    private func trimHistory(limit: Int = HistoryStore.maximumEvents) {
        let cutoff = settings.retentionDays > 0 ? Date().addingTimeInterval(-Double(settings.retentionDays) * 86400) : Date.distantPast
        events.removeAll { $0.ended != nil && $0.started < cutoff }
        var excess = max(0, events.count - limit)
        events.removeAll { event in
            guard excess > 0, event.ended != nil else { return false }
            excess -= 1
            return true
        }
        if Date().timeIntervalSince(lastPrune) > 60 {
            if canSaveHistory { do { try historyStore?.prune(days: settings.retentionDays) } catch { historyError = error.localizedDescription } }
            lastPrune = Date()
        }
    }

    @objc private func showSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(settings: settings,
                onChange: { [weak self] in self?.settingsChanged() },
                onClear: { [weak self] in self?.confirmClearHistory() })
        }
        refreshSettings(); settingsWindow?.present()
    }

    private func refreshSettings() {
        let storageStatus: String
        if settings.historyErasePending {
            let detail = historyError.map { ": \($0)" } ?? ""
            storageStatus = "Could not erase saved history\(detail). Saving is paused. Try turning saving on again or restarting to retry."
        } else {
            storageStatus = historyError.map { "History unavailable: \($0). Existing storage has not been replaced." }
                ?? settings.historyDescription
        }
        settingsWindow?.updateStatus(history: storageStatus, helper: detection.helperStatus, input: detection.inputStatus)
    }

    private func applyHistoryPreference() {
        do {
            if settings.historyErasePending {
                // Keep the live display, but never persist these intervals again.
                // Do not load any rows from an old database, even during retry.
                for index in events.indices { events[index].historyIsMemoryOnly = true }
                let store = try historyStore ?? HistoryStore(directory: historyDirectory)
                try store.clear()
                settings.historyErasePending = false
                historyStore = store
                historyError = nil
            } else if settings.saveHistory && historyStore == nil {
                historyStore = try HistoryStore(directory: historyDirectory)
                historyError = nil
            }
        } catch {
            historyError = error.localizedDescription
            if settings.historyErasePending { settings.saveHistory = false }
        }
    }

    private func settingsChanged() {
        applyHistoryPreference()
        lastPrune = .distantPast; trimHistory()
        detection.configure(openAI: settings.detectOpenAI, input: settings.detectInput)
        rebuildMenu(); refreshStatus()
    }

    private func identify(_ target: String) -> (String, String, NSImage?) {
        if target == "App inventory" { return (target, "App inventory", NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)) }
        let workspace = NSWorkspace.shared
        let url: URL?
        if target.hasPrefix("/") { url = URL(fileURLWithPath: target) }
        else { url = workspace.urlForApplication(withBundleIdentifier: target) ?? workspace.fullPath(forApplication: target).map { URL(fileURLWithPath: $0) } }
        guard let url else { return (target, target, NSImage(systemSymbolName: "app", accessibilityDescription: nil)) }
        let bundle = Bundle(url: url)
        let name = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
        return (bundle?.bundleIdentifier ?? url.path, name, workspace.icon(forFile: url.path))
    }

    private func handle(_ message: [String: Any]) -> [String: Any] {
        let kind = message["kind"] as? String ?? ""
        if kind == "preferences" { return ["additionalNarration": settings.additionalNarration] }
        if kind == "status" {
            return ["paused": paused, "blockedApps": Array(blocked), "monitoredSessions": clients.count,
                    "savedHistory": canSaveHistory, "historyError": historyError ?? "", "additionalNarration": settings.additionalNarration,
                    "openAIDetection": detection.helperStatus, "inputDetection": detection.inputStatus,
                    "events": events.suffix(30).map {
                ["app": $0.appName, "appKey": $0.appKey, "action": $0.action,
                 "active": $0.ended == nil, "source": $0.source, "thread": $0.thread,
                 "blocked": $0.blocked, "interrupted": $0.interrupted,
                 "origin": $0.origin.rawValue, "canStop": $0.canStop,
                 "stepID": $0.stepID ?? "", "stepTitle": $0.stepTitle ?? "", "narration": $0.narration ?? ""] as [String: Any]
            }]
        }
        guard let id = message["id"] as? String, id.count < 128 else { return ["allowed": false] }
        if kind == "client" {
            clients.insert(id)
            refreshStatus()
            if menuOpen { rebuildMenu() }
            return ["allowed": true]
        }
        if kind == "begin" {
            guard let target = message["app"] as? String, target.count < 1024,
                  let action = message["action"] as? String, action.count < 80 else { return ["allowed": false] }
            let (key, name, icon) = identify(target)
            let denied = paused || blocked.contains(key)
            let thread = String((message["thread"] as? String ?? "").prefix(128))
            let identity = threadResolver.resolve(thread)
            var source = String((message["source"] as? String ?? "Computer Use").prefix(80))
            if source == "Codex computer use", identity != nil { source = "T3 · Codex" }
            var event = AccessEvent(id: id, appKey: key, appName: name, icon: icon,
                action: action, source: source, thread: thread, started: Date())
            event.stepID = Self.descriptionText(message["stepID"], limit: 128)
            if event.stepID != nil {
                event.stepTitle = Self.descriptionText(message["stepTitle"], limit: 80)
                // Stale tool schemas must not keep collecting narration after the user disables it.
                event.narration = settings.additionalNarration ? Self.descriptionText(message["narration"], limit: 320) : nil
            }
            if let identity {
                event.threadTitle = identity.title; event.threadLink = identity.url?.absoluteString
            }
            if denied { event.blocked = true; event.ended = event.started }
            appendEvent(event)
            trimHistory()
            refreshStatus()
            if menuOpen { rebuildMenu() }
            return ["allowed": !denied]
        }
        if kind == "end" || kind == "disconnected" {
            clients.remove(id)
            if let index = events.lastIndex(where: { $0.id == id && $0.ended == nil }) {
                events[index].ended = Date()
                events[index].success = message["success"] as? Bool
                events[index].interrupted = kind == "disconnected"
                persist(events[index])
            }
            trimHistory()
            refreshStatus()
            if menuOpen { rebuildMenu() }
            return ["ok": true]
        }
        return ["allowed": false]
    }

    private static func descriptionText(_ value: Any?, limit: Int) -> String? {
        guard let value = value as? String else { return nil }
        let cleaned = value.unicodeScalars.map { scalar -> String in
            let category = scalar.properties.generalCategory
            return category == .control || category == .format ? " " : String(scalar)
        }.joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return cleaned.isEmpty ? nil : String(cleaned.prefix(limit))
    }

    private var latestByApp: [AccessEvent] {
        var seen = Set<String>()
        return events.reversed().filter { seen.insert($0.appKey).inserted }.sorted { $0.appName < $1.appName }
    }

    private func refreshStatus() {
        let active = events.filter { $0.ended == nil }
        let recent = events.last.map { !$0.blocked && Date().timeIntervalSince($0.started) < 3 } ?? false
        activityIndicator.update(button: status.button, active: settings.showActivityDot && (!active.isEmpty || recent), paused: settings.showActivityDot && paused)
        status.button?.title = ""
        status.button?.setAccessibilityLabel(MonitorIdentity.name)
        let apps = Array(Set(active.map(\.appName))).sorted().joined(separator: ", ")
        status.button?.toolTip = paused ? "Integrated access stopped; observed activity may continue" : apps.isEmpty ? "\(MonitorIdentity.name): no activity detected" : "Computer Use: \(apps)"
        refreshActivityWindow()
        refreshSettings()
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu == self.menu {
            menuOpen = true
            pairedDevices?.tick(menuOpen: true)
            rebuildMenu()
        }
    }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    private func refreshOpenMenu() {
        let signature = latestByApp.map { "\($0.id):\(Int(Date().timeIntervalSince($0.started) / 10)):\($0.ended != nil)" }.joined()
        if signature != lastMenuSignature { lastMenuSignature = signature; rebuildMenu() }
    }

    private func info(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func command(_ title: String, _ action: Selector, object: Any? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self; item.representedObject = object
        return item
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        let use = NSMenuItem(title: "Computer Use", action: nil, keyEquivalent: "")
        let heading = NSMutableAttributedString(string: "Computer Use", attributes: [.font: NSFont.systemFont(ofSize: 14, weight: .semibold)])
        let recent = latestByApp.filter { (!$0.canStop || (!paused && !blocked.contains($0.appKey))) && !$0.blocked && ($0.ended == nil || Date().timeIntervalSince($0.started) < 60) }
        if !recent.isEmpty {
            heading.append(NSAttributedString(string: "     "))
            for event in recent.prefix(6) {
                if let icon = event.icon?.copy() as? NSImage {
                    icon.size = NSSize(width: 18, height: 18)
                    let attachment = NSTextAttachment(); attachment.image = icon
                    attachment.bounds = NSRect(x: 0, y: -3, width: 18, height: 18)
                    heading.append(NSAttributedString(attachment: attachment))
                }
            }
            if recent.count > 6 { heading.append(NSAttributedString(string: " +\(recent.count - 6)")) }
        }
        use.attributedTitle = heading
        let cursor = StatusIcon.cursor.copy() as? NSImage
        cursor?.size = NSSize(width: 16, height: 17.33)
        use.image = cursor
        let apps = NSMenu()
        let activeApps = Set(events.filter { $0.ended == nil }.map(\.appKey))
        let menuEvents = appMenuEvents(activeApps: activeApps)
        for event in menuEvents {
            let stopped = event.canStop && blocked.contains(event.appKey)
            let item = event.canStop ? command(stopped ? "Resume Using \(event.appName)" : "Stop Using \(event.appName)", #selector(toggleApp(_:)), object: event.appKey) : info(event.appName)
            item.toolTip = event.canStop ? "Stops new requests through integrated tools only." : "Observed activity · stop control unavailable"
            let icon = event.icon?.copy() as? NSImage; icon?.size = NSSize(width: 18, height: 18); item.image = icon
            apps.addItem(item)
            let active = events.filter { $0.appKey == event.appKey && $0.ended == nil }
            let ago = Int(Date().timeIntervalSince(event.started))
            let age = ago < 60 ? "\(max(0, ago))s ago" : "\(ago / 60)m ago"
            let detail = stopped ? "Integrated access stopped" : !active.isEmpty ? "\(active.last!.action) active" : event.blocked ? "Last request blocked · \(age)" : event.interrupted ? "Observation interrupted · \(age)" : event.origin != .integration ? "Observed · \(age)" : "Last access: \(event.action.lowercased()), \(age)\(event.success == false ? " · failed" : "")"
            let status = info(detail); status.indentationLevel = 1; apps.addItem(status)
            if let title = (active.last ?? event).stepTitle {
                let label = title.count > 42 ? String(title.prefix(41)) + "…" : title
                let task = info("Task: \(label)"); task.indentationLevel = 1
                task.toolTip = "Agent-reported task: \(title)"
                apps.addItem(task)
            }
            let source = info(event.source)
            source.indentationLevel = 1; apps.addItem(source)
            let threads = Dictionary(grouping: events.filter { $0.appKey == event.appKey && !$0.thread.isEmpty }, by: \.thread)
            for (thread, activity) in threads.sorted(by: { $0.value.last!.started > $1.value.last!.started }).prefix(5) {
                let identity = threadResolver.resolve(thread)
                let title = identity?.title ?? activity.last?.threadTitle ?? "Thread \(thread.prefix(8))"
                let label = title.count > 42 ? String(title.prefix(41)) + "…" : title
                let item: NSMenuItem
                if let url = identity?.url ?? activity.last?.threadLink.flatMap(URL.init(string:)) { item = command(label, #selector(openThread(_:)), object: url) }
                else { item = info(label) }
                item.toolTip = title + (activity.contains { $0.ended == nil } ? " · access in progress" : " · recent access")
                item.indentationLevel = 1
                item.image = NSImage(systemSymbolName: "bubble.left", accessibilityDescription: nil)
                apps.addItem(item)
            }
        }
        let known = Set(menuEvents.map(\.appKey))
        for key in blocked.subtracting(known).sorted() {
            let (_, name, _) = identify(key)
            apps.addItem(command("Resume Using \(name)", #selector(toggleApp(_:)), object: key))
        }
        if apps.items.isEmpty { apps.addItem(info("No monitored app access yet")) }
        use.submenu = apps; menu.addItem(use)
        menu.addItem(.separator())
        menu.addItem(command("Open Activity…", #selector(showActivity)))
        let activeCount = events.filter { $0.ended == nil }.count
        menu.addItem(info(paused ? "Integrated tools paused" : activeCount > 0 ? "\(activeCount) active item\(activeCount == 1 ? "" : "s")" : "No activity detected"))
        menu.addItem(command(paused ? "Resume Integrated Access" : "Stop Integrated Access", #selector(togglePause)))
        if pairedDevices != nil || pairedDevicesError != nil { menu.addItem(pairedDeviceMenu()) }
        menu.addItem(.separator())
        let coverage = NSMenuItem(title: "Coverage", action: nil, keyEquivalent: "")
        let details = NSMenu()
        details.addItem(info("Integrated tools: details + controls"))
        details.addItem(info(settings.detectOpenAI ? "OpenAI helper: observing sessions" : "OpenAI helper: off"))
        details.addItem(info("System input: \(detection.inputStatus)"))
        details.addItem(.separator())
        details.addItem(info("Observed sources cannot be stopped"))
        details.addItem(info("Some automation is not observable"))
        coverage.submenu = details
        menu.addItem(coverage)
        menu.addItem(.separator())
        menu.addItem(command("Settings…", #selector(showSettings)))
        menu.addItem(command("Clear History…", #selector(confirmClearHistory)))
        menu.addItem(command("Quit", #selector(quit)))
    }

    private func appMenuEvents(activeApps: Set<String>) -> [AccessEvent] {
        Array(latestByApp.sorted {
            if activeApps.contains($0.appKey) != activeApps.contains($1.appKey) { return activeApps.contains($0.appKey) }
            return $0.started > $1.started
        }.prefix(max(20, activeApps.count)))
    }

    @objc private func toggleApp(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        toggleAppKey(key)
    }
    private func toggleAppKey(_ key: String) {
        setAppBlocked(key, to: !blocked.contains(key))
    }
    private func setAppBlocked(_ key: String, to shouldBlock: Bool) {
        guard blocked.contains(key) != shouldBlock else { return }
        if shouldBlock { blocked.insert(key) } else { blocked.remove(key) }
        defaults.set(Array(blocked), forKey: "blockedApps")
        rebuildMenu(); refreshStatus()
    }
    @objc private func togglePause() {
        setPaused(!paused)
    }
    private func setPaused(_ value: Bool) {
        guard paused != value else { return }
        paused = value
        defaults.set(paused, forKey: "paused")
        rebuildMenu(); refreshStatus()
    }
    private func clearRecent() {
        // Do not clear the pending full-erase error via the completed-only action.
        guard !settings.historyErasePending else { refreshStatus(); return }
        do {
            if let historyStore { try historyStore.clear(completedOnly: true) }
            else if historyError != nil {
                try HistoryStore.eraseUnreadableStorage()
                historyStore = try HistoryStore(directory: historyDirectory)
                for event in events where event.ended == nil { persist(event) }
            }
            historyError = nil
        } catch { historyError = error.localizedDescription; refreshStatus(); return }
        events.removeAll { $0.ended != nil }; rebuildMenu(); refreshStatus()
    }
    @objc private func confirmClearHistory() {
        let alert = NSAlert(); alert.messageText = "Clear activity history?"
        alert.informativeText = "This erases completed and observed history from this Mac. In-progress items and access restrictions remain."
        alert.addButton(withTitle: "Clear History"); alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { clearRecent() }
    }
    @objc private func openThread(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        openThreadURL(url)
    }
    private func openThreadURL(_ url: URL) {
        guard ["t3code", "t3code-dev"].contains(url.scheme ?? ""), url.host == "threads" else { return }
        let workspace = NSWorkspace.shared
        guard let application = workspace.urlForApplication(toOpen: url) else {
            showThreadOpenError("Open or install T3 Code, then try this thread again.")
            return
        }
        workspace.open([url], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            if let error {
                DispatchQueue.main.async { self?.showThreadOpenError(error.localizedDescription) }
            }
        }
    }
    private func showThreadOpenError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t open the T3 thread"
        alert.informativeText = message
        alert.runModal()
    }
    @objc private func quit() { NSApp.terminate(nil) }
    private func showError(_ message: String) {
        let alert = NSAlert(); alert.messageText = "\(MonitorIdentity.name) couldn’t start"; alert.informativeText = message
        alert.runModal(); NSApp.terminate(nil)
    }

    func prepareExampleMenu(items: [ActivityItem], autosaveName: String) -> NSStatusItem {
        // Example captures never start the socket server, detectors, or history store.
        events = items.map { item in
            var event = item.event
            event.threadTitle = item.threadTitle
            event.threadLink = item.threadURL?.absoluteString
            return event
        }.sorted { $0.started < $1.started }
        clients = ["example-session"]
        status = NSStatusBar.system.statusItem(withLength: StatusIcon.itemLength)
        status.autosaveName = autosaveName
        status.button?.image = StatusIcon.cursor
        status.button?.imageScaling = .scaleNone
        status.menu = menu
        menu.delegate = self
        rebuildMenu()
        refreshStatus()
        return status
    }

    func runSelfTest() {
        status = NSStatusBar.system.statusItem(withLength: StatusIcon.itemLength)
        status.button?.image = StatusIcon.cursor
        status.button?.imageScaling = .scaleNone
        status.menu = menu
        let fixtures = FileManager.default.temporaryDirectory.appendingPathComponent("accessbar-app-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: fixtures) }
        func fixture(_ name: String, _ bundleID: String) -> String {
            let bundle = fixtures.appendingPathComponent(name + ".app")
            let contents = bundle.appendingPathComponent("Contents")
            try! FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist: [String: Any] = ["CFBundleName":name, "CFBundleIdentifier":bundleID, "CFBundlePackageType":"APPL"]
            let data = try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try! data.write(to: contents.appendingPathComponent("Info.plist"))
            return bundle.path
        }
        let alpha = fixture("Example Alpha", "local.accessbar.test.alpha")
        let beta = fixture("Example Beta", "local.accessbar.test.beta")
        let first: [String: Any] = ["kind":"begin", "id":"test-1", "app":alpha, "action":"Reading"]
        let second: [String: Any] = ["kind":"begin", "id":"test-2", "app":beta, "action":"Typing"]
        precondition(handle(first)["allowed"] as? Bool == true)
        precondition(handle(second)["allowed"] as? Bool == true)
        rebuildMenu()
        let submenu = menu.items[0].submenu!
        precondition(submenu.items.contains { $0.title == "Stop Using Example Alpha" })
        precondition(submenu.items.contains { $0.title == "Stop Using Example Beta" })
        precondition(latestByApp.count == 2)
        let stop = submenu.items.first { $0.title == "Stop Using Example Alpha" }!
        toggleApp(stop)
        precondition(handle(["kind":"begin", "id":"test-3", "app":"local.accessbar.test.alpha", "action":"Clicking"])["allowed"] as? Bool == false)
        precondition(handle(["kind":"begin", "id":"test-4", "app":beta, "action":"Reading"])["allowed"] as? Bool == true)
        togglePause()
        precondition(handle(second)["allowed"] as? Bool == false)
        togglePause()
        toggleApp(stop)
        precondition(handle(first)["allowed"] as? Bool == true)
        let remoteKey = "local.accessbar.test.alpha"
        precondition(remoteStatus(command: .setApp(key: remoteKey, blocked: true))?.apps.first { $0.key == remoteKey }?.blocked == true)
        precondition(handle(first)["allowed"] as? Bool == false)
        precondition(remoteStatus(command: .setApp(key: remoteKey, blocked: false))?.apps.first { $0.key == remoteKey }?.blocked == false)
        precondition(remoteStatus(command: .setPaused(true))?.paused == true)
        precondition(handle(first)["allowed"] as? Bool == false)
        precondition(remoteStatus(command: .setPaused(false))?.paused == false)
        precondition(remoteStatus(command: .setApp(key: "unknown.app", blocked: true)) == nil)
        _ = handle(["kind":"end", "id":"test-1", "success":true])
        _ = handle(["kind":"disconnected", "id":"test-4"])
        precondition(events.last { $0.id == "test-4" }?.ended != nil)
        precondition(events.last { $0.id == "test-3" }?.blocked == true)
        precondition(events.last { $0.id == "test-4" }?.interrupted == true)
        precondition(events.last { $0.id == "test-4" }?.success == nil)
        let activeIDs = events.filter { $0.ended == nil }.map(\.id)
        clearRecent()
        precondition(events.map(\.id) == activeIDs)
        for index in 0..<305 {
            events.append(AccessEvent(id: "history-\(index)", appKey: "example", appName: "Example", icon: nil,
                action: "Reading", source: "Test", thread: "", started: Date(), ended: Date(), success: true))
        }
        trimHistory(limit: 300)
        precondition(events.count == 300 && events.filter { $0.ended == nil }.map(\.id) == activeIDs)
        precondition(events.last?.id == "history-304")
        for index in 0..<25 {
            events.append(AccessEvent(id: "menu-\(index)", appKey: "example.\(index)", appName: "Example \(index)", icon: nil,
                action: "Reading", source: "Test", thread: "", started: Date(), ended: Date(), success: true))
        }
        events.append(AccessEvent(id: "old-live", appKey: "example.live", appName: "Still Active", icon: nil,
            action: "Reading", source: "Test", thread: "", started: .distantPast))
        rebuildMenu()
        precondition(menu.items[0].submenu!.items.contains { $0.title == "Stop Using Still Active" })
        precondition(handle(["kind": "preferences"])["additionalNarration"] as? Bool == false)
        var described: [String: Any] = ["kind": "begin", "id": "described-off", "app": alpha, "action": "Reading",
            "stepID": "example-step", "stepTitle": "  Read\n\u{202E}the example  ", "narration": "Inspect its heading"]
        _ = handle(described)
        precondition(events.last?.stepTitle == "Read the example" && events.last?.narration == nil)
        settings.additionalNarration = true
        described["id"] = "described-on"; _ = handle(described)
        precondition(events.last?.narration == "Inspect its heading")
        settings.additionalNarration = false
        described["id"] = "described-stale"; _ = handle(described)
        precondition(events.last?.stepID == "example-step" && events.last?.narration == nil)
        described["id"] = "described-missing-context"; described.removeValue(forKey: "stepID"); _ = handle(described)
        precondition(events.last?.stepTitle == nil && events.last?.narration == nil)
        print("PASS: app and global blocking, denied/interrupted history, completion, and active requests surviving clear/retention")
        print("PASS: default-off narration, live settings, title sanitization, and rejection of stale narration")
        try! testProspectiveHistory(in: fixtures.appendingPathComponent("history"), app: alpha)
        try! Self.testFailedHistoryErase(in: fixtures.appendingPathComponent("failed-history"))
        NSStatusBar.system.removeStatusItem(status)
    }

    private func testProspectiveHistory(in directory: URL, app: String) throws {
        events.removeAll()
        historyStore = try HistoryStore(directory: directory)
        defer { historyStore = nil }
        func begin(_ id: String) {
            _ = handle(["kind": "begin", "id": id, "app": app, "action": "Reading"])
        }
        func end(_ id: String) {
            _ = handle(["kind": "end", "id": id, "success": true])
        }
        func savedIDs() throws -> Set<String> {
            Set(try HistoryStore(directory: directory).load().map(\.id))
        }

        settings.saveHistory = true
        begin("erased")
        end("erased")
        begin("active-before-erase")
        precondition(try! savedIDs() == ["erased", "active-before-erase"])

        settings.saveHistory = false
        applyHistoryPreference()
        precondition(try! savedIDs().isEmpty)
        begin("finished-while-off")
        end("finished-while-off")
        begin("active-while-off")
        // Observed events must follow the same persistence policy as integration events.
        recordObservation(AccessEvent(id: "observed-while-off", appKey: "example", appName: "Example",
                                      action: "Reading", source: "Test", thread: "", started: Date()))
        precondition(try! savedIDs().isEmpty)

        settings.saveHistory = true
        applyHistoryPreference()
        precondition(events.count == 5)
        precondition(try! savedIDs().isEmpty)
        end("active-before-erase")
        endObservation("observed-while-off", interrupted: false)
        precondition(try! savedIDs().isEmpty)
        begin("started-after-enable")

        applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        let reopened = try HistoryStore(directory: directory).load()
        precondition(reopened.map(\.id) == ["started-after-enable"])
        precondition(reopened[0].ended != nil && reopened[0].interrupted)
        print("PASS: history erasure stays intact through re-enable, completion, and restart")
    }

    private static func testFailedHistoryErase(in directory: URL) throws {
        let suite = "local.accessbar.failed-erase.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let first = AccessBar(defaults: prefs, historyDirectory: directory)
        first.loadHistory()

        func event(_ id: String) -> AccessEvent {
            AccessEvent(id: id, appKey: "", appName: "Example", action: "Reading",
                        source: "Test", thread: "", started: Date())
        }
        func savedIDs() throws -> [String] {
            try HistoryStore(directory: directory).load().map(\.id)
        }

        first.appendEvent(event("stored-before-erase"))
        var db: OpaquePointer?
        let opened = sqlite3_open(directory.appendingPathComponent("history.sqlite").path, &db)
        defer { sqlite3_close(db) }
        precondition(opened == SQLITE_OK)
        precondition(sqlite3_exec(db, """
            CREATE TRIGGER fail_erase BEFORE DELETE ON events
            BEGIN SELECT RAISE(ABORT, 'fixture erase failure'); END;
            """, nil, nil, nil) == SQLITE_OK)

        first.settings.saveHistory = false
        first.applyHistoryPreference()
        first.settings.saveHistory = true
        first.applyHistoryPreference()
        precondition(first.settings.historyErasePending && !first.settings.saveHistory && !first.canSaveHistory)
        precondition(first.historyError?.contains("fixture erase failure") == true)
        first.appendEvent(event("not-saved-while-pending"))
        first.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        precondition(try! savedIDs() == ["stored-before-erase"])

        // Simulate quitting between requesting re-enable and handling its result.
        // A fresh delegate must use the pending flag even if saving was requested.
        first.settings.saveHistory = true
        let restarted = AccessBar(defaults: UserDefaults(suiteName: suite)!, historyDirectory: directory)
        restarted.loadHistory()
        precondition(restarted.events.isEmpty && !restarted.settings.saveHistory && !restarted.canSaveHistory)
        precondition(restarted.historyError?.contains("fixture erase failure") == true)
        restarted.appendEvent(event("still-pending-after-restart"))

        precondition(sqlite3_exec(db, "DROP TRIGGER fail_erase", nil, nil, nil) == SQLITE_OK)
        restarted.settings.saveHistory = true
        restarted.applyHistoryPreference()
        precondition(!restarted.settings.historyErasePending && restarted.canSaveHistory && restarted.historyError == nil)
        restarted.appendEvent(event("started-after-retry"))
        restarted.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        precondition(try! savedIDs() == ["started-after-retry"])
        let recovered = AccessBar(defaults: UserDefaults(suiteName: suite)!, historyDirectory: directory)
        recovered.loadHistory()
        precondition(recovered.events.map(\.id) == ["started-after-retry"])
        print("PASS: failed erasure suspends saving, survives restart, and retries before new history is saved")
    }
}

private extension AccessBar {
    func remoteStatus(command: DeviceCommand?) -> DeviceStatus? {
        let controllable = Set(events.lazy.filter(\.canStop).map(\.appKey))
        switch command {
        case .setPaused(let value):
            setPaused(value)
        case .setApp(let key, let value):
            guard blocked.contains(key) || controllable.contains(key) else { return nil }
            setAppBlocked(key, to: value)
        case nil: break
        }

        let active = events.filter { $0.ended == nil }
        let latestActions = Dictionary(active.map { ($0.appKey, $0.action) }, uniquingKeysWith: { _, last in last })
        let allApps = latestByApp
        let visible = Set(appMenuEvents(activeApps: Set(latestActions.keys)).map(\.appKey))
        let appEvents = allApps.filter { visible.contains($0.appKey) || controllable.contains($0.appKey) }
        var apps = appEvents.map { event in
            DeviceStatus.App(key: event.appKey, name: event.appName,
                             canStop: controllable.contains(event.appKey) || blocked.contains(event.appKey),
                             blocked: blocked.contains(event.appKey), activeAction: latestActions[event.appKey])
        }
        for key in blocked.subtracting(appEvents.map(\.appKey)).sorted() {
            apps.append(DeviceStatus.App(key: key, name: identify(key).1, canStop: true,
                                         blocked: true, activeAction: latestActions[key]))
        }
        return DeviceStatus(paused: paused, activeCount: active.count, apps: apps)
    }

    func pairedDeviceMenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Paired Devices", action: nil, keyEquivalent: "")
        let devicesMenu = NSMenu()
        item.submenu = devicesMenu
        guard let pairedDevices else {
            devicesMenu.addItem(info("Paired devices unavailable"))
            if let pairedDevicesError { devicesMenu.items.last?.toolTip = pairedDevicesError }
            return item
        }

        for device in pairedDevices.devices.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
            devicesMenu.addItem(deviceMenuItem(device, pairedDevices: pairedDevices))
        }
        if !pairedDevices.devices.isEmpty { devicesMenu.addItem(.separator()) }
        devicesMenu.addItem(command("Pair a Mac…", #selector(pairMac)))
        devicesMenu.addItem(command(pairedDevices.isSharing ? "Stop Sharing This Mac" : "Share This Mac",
                                    #selector(toggleDeviceSharing)))
        if pairedDevices.isSharing {
            if pairedDevices.canInvite {
                devicesMenu.addItem(command("Copy 5-Minute Pairing Code", #selector(copyPairingCode)))
            } else {
                let waiting = info(pairedDevices.sharingError == nil ? "Waiting for LAN or Tailscale" : "Sharing unavailable")
                waiting.toolTip = pairedDevices.sharingError
                devicesMenu.addItem(waiting)
            }
        }
        if !pairedDevices.controllers.isEmpty {
            let controllers = NSMenuItem(title: "Paired Controllers", action: nil, keyEquivalent: "")
            let controllerMenu = NSMenu()
            for controller in pairedDevices.controllers {
                controllerMenu.addItem(command("Revoke \(controller.name)…", #selector(revokeController(_:)), object: controller.id))
            }
            controllers.submenu = controllerMenu
            devicesMenu.addItem(controllers)
        }
        return item
    }

    func deviceMenuItem(_ device: PairedDevice, pairedDevices: PairedDevices) -> NSMenuItem {
        let connection = pairedDevices.connection(for: device.id)
        let state = connection.map { "Online · \($0.via)" } ?? (pairedDevices.isChecking(device.id) ? "Checking…" : "Offline")
        let item = NSMenuItem(title: "\(device.name) · \(state)", action: nil, keyEquivalent: "")
        let actions = NSMenu()
        item.submenu = actions
        if let status = connection?.status {
            if status.activeCount > 0 {
                actions.addItem(info("\(status.activeCount) active item\(status.activeCount == 1 ? "" : "s")"))
            } else {
                actions.addItem(info("No activity detected"))
            }
            let busy = pairedDevices.isSendingControl(device.id)
            let title = status.paused ? "Resume Integrated Access" : "Stop Integrated Access"
            actions.addItem(busy ? info("Updating Integrated Access…") :
                command(title, #selector(controlPairedDevice(_:)), object: (device.id, DeviceCommand.setPaused(!status.paused))))
            let apps = NSMenu()
            for app in status.apps {
                if app.canStop && !busy {
                    let title = app.blocked ? "Resume Using \(app.name)" : "Stop Using \(app.name)"
                    apps.addItem(command(title, #selector(controlPairedDevice(_:)),
                                         object: (device.id, DeviceCommand.setApp(key: app.key, blocked: !app.blocked))))
                } else {
                    apps.addItem(info(app.name))
                }
                var detail: [String] = []
                if app.blocked { detail.append("Integrated access stopped") }
                if let action = app.activeAction { detail.append("\(action) active") }
                if !detail.isEmpty {
                    let status = info(detail.joined(separator: " · "))
                    status.indentationLevel = 1
                    apps.addItem(status)
                }
            }
            if !apps.items.isEmpty {
                let appControls = NSMenuItem(title: "Computer Use by App", action: nil, keyEquivalent: "")
                appControls.submenu = apps
                actions.addItem(appControls)
            }
            actions.addItem(.separator())
        }
        actions.addItem(command("Check Now", #selector(checkPairedDevice(_:)), object: device.id))
        actions.addItem(command("Forget Device…", #selector(forgetPairedDevice(_:)), object: device.id))
        return item
    }

    @objc func toggleDeviceSharing() {
        guard let pairedDevices else { return }
        do { try pairedDevices.setSharing(!pairedDevices.isSharing) }
        catch { showDeviceError(error) }
    }

    @objc func copyPairingCode() {
        guard let pairedDevices else { return }
        do {
            let code = try pairedDevices.pairingCode()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
        } catch { showDeviceError(error) }
    }

    @objc func pairMac() {
        guard let pairedDevices else { return }
        let alert = NSAlert()
        alert.messageText = "Pair a Mac"
        alert.informativeText = "On the other Mac, open Paired Devices, share that Mac, and copy its pairing code. Both Macs need to be on the same LAN or Tailscale network."
        let code = NSTextField(frame: NSRect(x: 0, y: 0, width: 390, height: 24))
        code.placeholderString = "Paste pairing code"
        code.setAccessibilityLabel("Pairing code")
        alert.accessoryView = code
        alert.addButton(withTitle: "Pair")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = code
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        pairedDevices.pair(code: code.stringValue) { [weak self] result in
            switch result {
            case .success(let device):
                let confirmation = NSAlert()
                confirmation.messageText = "Paired with \(device.name)"
                confirmation.informativeText = "Open Paired Devices to check its activity or control integrated access."
                confirmation.runModal()
            case .failure(let error): self?.showDeviceError(error)
            }
        }
    }

    @objc func controlPairedDevice(_ sender: NSMenuItem) {
        guard let (id, command) = sender.representedObject as? (UUID, DeviceCommand),
              let pairedDevices, let device = pairedDevices.devices.first(where: { $0.id == id }) else { return }
        pairedDevices.refresh(device, command: command) { [weak self] error in
            if let error { self?.showDeviceError(error) }
        }
    }

    @objc func checkPairedDevice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let pairedDevices, let device = pairedDevices.devices.first(where: { $0.id == id }) else { return }
        pairedDevices.refresh(device)
    }

    @objc func forgetPairedDevice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let pairedDevices, let device = pairedDevices.devices.first(where: { $0.id == id }) else { return }
        guard confirmDeviceRemoval("Forget \(device.name)?", action: "Forget Device") else { return }
        do { try pairedDevices.forget(id) }
        catch { showDeviceError(error) }
    }

    @objc func revokeController(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let pairedDevices, let controller = pairedDevices.controllers.first(where: { $0.id == id }) else { return }
        guard confirmDeviceRemoval("Revoke access for \(controller.name)?", action: "Revoke Access") else { return }
        do { try pairedDevices.revoke(id) }
        catch { showDeviceError(error) }
    }

    func confirmDeviceRemoval(_ message: String, action: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    func showDeviceError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Paired Devices"
        alert.informativeText = error.localizedDescription
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

final class ControlServer {
    private let fd: Int32
    private let path: String
    private let handler: ([String: Any]) -> [String: Any]
    private let queue = DispatchQueue(label: "accessbar.socket", attributes: .concurrent)

    init(handler: @escaping ([String: Any]) -> [String: Any]) throws {
        self.handler = handler
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/AccessBar")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(dir.path, 0o700)
        path = dir.appendingPathComponent("control.sock").path
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.error("Could not create the local socket") }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { close(fd); throw Self.error("Socket path is too long") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        let running = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 } }
        close(probe)
        guard !running else { close(fd); throw Self.error("\(MonitorIdentity.name) is already running") }
        unlink(path)
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard result == 0, listen(fd, 32) == 0 else { close(fd); throw Self.error("Could not listen for app-access events") }
        chmod(path, 0o600)
        queue.async { [weak self] in self?.acceptConnections() }
    }

    private static func error(_ message: String) -> NSError { NSError(domain: "AccessBar", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }

    private func acceptConnections() {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 { if errno == EINTR { continue }; return }
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { close(client); continue }
            var one: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            queue.async { [weak self] in self?.serve(client) }
        }
    }

    private func serve(_ client: Int32) {
        var ids = Set<String>()
        defer {
            close(client)
            for id in ids { DispatchQueue.main.sync { _ = handler(["kind": "disconnected", "id": id]) } }
        }
        var data = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let size = recv(client, &buffer, buffer.count, 0)
            if size <= 0 { return }
            data.append(contentsOf: buffer.prefix(size))
            if data.count > 65536 { return }
            while let end = data.firstIndex(of: 10) {
                let line = Data(data[..<end]); data.removeSubrange(...end)
                guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
                let response = DispatchQueue.main.sync { handler(message) }
                if let id = message["id"] as? String {
                    if ["begin", "client"].contains(message["kind"] as? String ?? ""), response["allowed"] as? Bool == true { ids.insert(id) }
                    if message["kind"] as? String == "end" { ids.remove(id) }
                }
                guard var bytes = try? JSONSerialization.data(withJSONObject: response) else { return }
                bytes.append(10)
                let written: Bool = bytes.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return false }; var offset = 0
                    while offset < raw.count { let count = send(client, base.advanced(by: offset), raw.count - offset, 0); if count <= 0 { return false }; offset += count }
                    return true
                }
                if !written { return }
            }
        }
    }
    deinit { shutdown(fd, SHUT_RDWR); close(fd); unlink(path) }
}

@main
enum AccessBarMain {
    static func main() {
        let application = NSApplication.shared
        if CommandLine.arguments.contains("--self-test") {
            let suite = "local.accessbar.tests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            let test = AccessBar(defaults: defaults)
            test.runSelfTest()
            ThreadResolver.selfTest()
            ActivityWindowController.selfTest()
            try! HistoryStore.selfTest()
            ActivityDetection.selfTest()
            SettingsWindowController.selfTest()
            try! PairedDevices.selfTest()
            defaults.removePersistentDomain(forName: suite)
            return
        }
        if let index = CommandLine.arguments.firstIndex(of: "--capture-examples"), CommandLine.arguments.count > index + 1 {
            do { try ExampleScreenshots.render(into: URL(fileURLWithPath: CommandLine.arguments[index + 1])) }
            catch { fputs("Screenshot capture failed: \(error)\n", stderr); exit(1) }
            return
        }
        let delegate = AccessBar()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}
