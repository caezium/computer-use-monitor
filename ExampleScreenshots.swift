import AppKit

enum ExampleScreenshots {
    static func render(into directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSApp.setActivationPolicy(.accessory)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.finishLaunching()
        let suite = "local.accessbar.examples.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = MonitorSettings(defaults)
        let now = Date()
        func item(_ id: String, _ app: String, _ bundle: String, _ action: String, _ task: String,
                  secondsAgo: Double, result: Bool? = true) -> ActivityItem {
            let icon = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle).map { NSWorkspace.shared.icon(forFile: $0.path) }
            var event = AccessEvent(id: id, appKey: bundle, appName: app, icon: icon, action: action,
                source: "T3 · Codex", thread: "example-\(bundle)", started: now.addingTimeInterval(-secondsAgo))
            event.stepID = id == "click" ? "reading" : id
            event.stepTitle = app == "Safari" ? "Check available train departures" : app == "TextEdit" ? "Write a comparison of the options" : "Read the sample document"
            if let result { event.ended = event.started.addingTimeInterval(0.6); event.success = result }
            return ActivityItem(event: event, threadTitle: task,
                                threadURL: URL(string: "t3code://threads/00000000-0000-0000-0000-000000000000/example-\(id)"))
        }
        var unknown = AccessEvent(id: "observed", appKey: "", appName: "Target app unknown", icon: nil,
            action: "Computer-use session", source: "OpenAI helper", thread: "", started: now.addingTimeInterval(-20))
        unknown.origin = .openAI
        unknown.detail = "Shared helper signal. Target app, individual actions, thread, and stop control are not exposed."
        let unknownItem = ActivityItem(event: unknown, threadTitle: "Thread unavailable", threadURL: nil)
        let items = [
            item("reading", "Safari", "com.apple.Safari", "Reading", "Compare train schedules", secondsAgo: 10, result: nil),
            unknownItem,
            item("document", "TextEdit", "com.apple.TextEdit", "Typing", "Draft a project checklist", secondsAgo: 45),
            item("preview", "Preview", "com.apple.Preview", "Reading", "Review a sample document", secondsAgo: 85),
            item("click", "Safari", "com.apple.Safari", "Clicking", "Compare train schedules", secondsAgo: 125),
        ]
        let activity = ActivityWindowController(onTogglePause: {}, onToggleApp: { _ in }, onOpenThread: { _ in }, onClear: {}, saveFrame: false)
        activity.window?.title = "Computer Use Monitor — Example activity"
        activity.present()
        activity.update(items: items, paused: false, blockedApps: [], sessions: 2,
                        historySummary: "Example data · Saved locally · 30 days")
        activity.selectEvent(id: "reading")
        try capture(activity.window!, to: directory.appendingPathComponent("activity.png"))
        activity.selectEvent(id: "observed")
        try capture(activity.window!, to: directory.appendingPathComponent("observed-activity.png"))
        activity.window?.orderOut(nil)
        let preferences = SettingsWindowController(settings: settings, isExample: true, onChange: {}, onClear: {})
        preferences.updateStatus(history: "Saved locally · 30 days", helper: "Listening for shared helper activity", input: "Off")
        preferences.present()
        try capture(preferences.window!, to: directory.appendingPathComponent("settings.png"))
        preferences.window?.orderOut(nil)
        if CommandLine.arguments.contains("--include-menu-bar") {
            try captureMenu(items: items, defaults: defaults, into: directory)
        }
        print("Captured example-data UI screenshots in \(directory.path)")
    }

    private static func captureMenu(items: [ActivityItem], defaults: UserDefaults, into directory: URL) throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw NSError(domain: "ComputerUseMonitor.Examples", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Menu-bar screenshots require Screen Recording permission."])
        }
        let isolatedHome = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let monitor = AccessBar(defaults: defaults, threadResolver: ThreadResolver(home: isolatedHome))
        let autosaveName = "example-\(UUID().uuidString)"
        let positionKey = "NSStatusItem Preferred Position \(autosaveName)"
        // Place the temporary item clear of a camera notch or crowded menu bar.
        UserDefaults.standard.set(0, forKey: positionKey)
        UserDefaults.standard.synchronize()
        let status = monitor.prepareExampleMenu(items: items, autosaveName: autosaveName)
        defer {
            NSStatusBar.system.removeStatusItem(status)
            UserDefaults.standard.removeObject(forKey: positionKey)
        }
        // Native menu materials must not blend personal windows into the capture.
        let backdrop = NSWindow(contentRect: NSScreen.screens[0].frame, styleMask: .borderless,
                                backing: .buffered, defer: false)
        backdrop.backgroundColor = NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1)
        backdrop.level = .floating
        backdrop.ignoresMouseEvents = true
        backdrop.orderFrontRegardless()
        defer { backdrop.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        guard let button = status.button, let window = button.window, let menu = status.menu else {
            throw NSError(domain: "ComputerUseMonitor.Examples", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "The native status item is not visible."])
        }
        // Capture only this status item's frame, excluding neighboring menu-bar items.
        let frame = window.frame
        let top = NSScreen.screens[0].frame.maxY
        let pointer = CGEvent(source: nil)?.location
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: frame.midX, y: top - frame.maxY + 3), mouseButton: .left)?.post(tap: .cghidEventTap)
        defer {
            if let pointer {
                CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pointer, mouseButton: .left)?.post(tap: .cghidEventTap)
            }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        let region = "\(Int(frame.minX)),\(Int(top - frame.maxY)),\(Int(frame.width)),\(Int(frame.height))"
        try screenshot(["-R\(region)"], to: directory.appendingPathComponent("menu-bar.png"))
        var captureError: Error?
        var captured = false
        let timer = Timer(timeInterval: 0.6, repeats: false) { _ in
            do {
                let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
                guard let popup = windows.first(where: {
                    ($0[kCGWindowOwnerPID as String] as? Int32) == getpid()
                        && ($0[kCGWindowLayer as String] as? Int) == Int(CGWindowLevelForKey(.popUpMenuWindow))
                }), let id = popup[kCGWindowNumber as String] as? Int else {
                    throw NSError(domain: "ComputerUseMonitor.Examples", code: 5,
                                  userInfo: [NSLocalizedDescriptionKey: "The native dropdown is not visible."])
                }
                try screenshot(["-l\(id)", "-o"], to: directory.appendingPathComponent("menu-bar-dropdown.png"))
                captured = true
            } catch { captureError = error }
            menu.cancelTracking()
        }
        RunLoop.main.add(timer, forMode: .eventTracking)
        RunLoop.main.add(timer, forMode: .common)
        button.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        timer.invalidate()
        withExtendedLifetime(monitor) {}
        if let captureError { throw captureError }
        guard captured else {
            throw NSError(domain: "ComputerUseMonitor.Examples", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: "The menu was dismissed before capture completed."])
        }
    }

    private static func screenshot(_ arguments: [String], to url: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-t", "png"] + arguments + [url.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "ComputerUseMonitor.Examples", code: 7,
                          userInfo: [NSLocalizedDescriptionKey: "macOS could not capture the menu-bar UI."])
        }
    }

    private static func capture(_ window: NSWindow, to url: URL) throws {
        // AppKit resolves application-icon representations and window appearance on the run loop.
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        guard let view = window.contentView?.superview,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw NSError(domain: "ComputerUseMonitor.Examples", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not render the window"])
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "ComputerUseMonitor.Examples", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not encode the screenshot"])
        }
        try data.write(to: url, options: .atomic)
    }
}
