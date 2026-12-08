import AppKit
import ServiceManagement

final class SettingsWindowController: NSWindowController {
    private let settings: MonitorSettings
    private let onChange: () -> Void
    private let onClear: () -> Void
    private let isExample: Bool
    private let history = NSButton(checkboxWithTitle: "Save history across restarts", target: nil, action: nil)
    private let retention = NSPopUpButton()
    private let helper = NSButton(checkboxWithTitle: "Detect shared OpenAI computer-use activity", target: nil, action: nil)
    private let input = NSButton(checkboxWithTitle: "Detect posted input from other processes", target: nil, action: nil)
    private let dot = NSButton(checkboxWithTitle: "Show the activity dot in the menu bar", target: nil, action: nil)
    private let openActivity = NSButton(checkboxWithTitle: "Open Activity when the monitor starts", target: nil, action: nil)
    private let login = NSButton(checkboxWithTitle: "Launch at login", target: nil, action: nil)
    private let narration = NSButton(checkboxWithTitle: "Ask connected agents for additional narration", target: nil, action: nil)
    private let detectorStatus = NSTextField(wrappingLabelWithString: "")
    private let storageStatus = NSTextField(wrappingLabelWithString: "")
    private let loginStatus = NSTextField(wrappingLabelWithString: "")

    init(settings: MonitorSettings, isExample: Bool = false, onChange: @escaping () -> Void, onClear: @escaping () -> Void) {
        self.settings = settings; self.isExample = isExample
        self.onChange = onChange; self.onClear = onClear
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 730),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "\(MonitorIdentity.name) — Settings"
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        buildContent()
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func present() {
        refresh(); showWindow(nil); window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }

    func updateStatus(history: String, helper: String, input: String) {
        storageStatus.stringValue = history
        detectorStatus.stringValue = "OpenAI: \(helper)\nSystem input: \(input)"
    }

    private func label(_ text: String, heading: Bool = false) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: heading ? 14 : 12, weight: heading ? .semibold : .regular)
        field.textColor = heading ? .labelColor : .secondaryLabelColor
        return field
    }

    private func buildContent() {
        guard let windowContent = window?.contentView else { return }
        let scroll = NSScrollView(frame: windowContent.bounds)
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false
        let content = SettingsContentView(frame: windowContent.bounds)
        scroll.documentView = content; windowContent.addSubview(scroll)
        let stack = NSStackView()
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 9
        func add(_ view: NSView) { stack.addArrangedSubview(view) }
        func section(_ title: String) {
            if !stack.arrangedSubviews.isEmpty {
                let separator = NSBox(); separator.boxType = .separator
                add(separator); separator.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                stack.setCustomSpacing(14, after: separator)
            }
            add(label(title, heading: true))
        }
        if isExample { add(label("EXAMPLE SETTINGS · No personal history or live controls")) }
        section("History")
        add(history)
        for (name, days) in [("7 days", 7), ("30 days", 30), ("90 days", 90), ("Until cleared", 0)] {
            retention.addItem(withTitle: name); retention.lastItem?.tag = days
        }
        let retentionRow = NSStackView(views: [label("Keep history for"), retention])
        retentionRow.spacing = 12; add(retentionRow)
        add(label("App, action, source, thread, tool descriptions, and time. No raw screenshots, typed text, or prompts. The latest 10,000 items are kept; in-progress activity is preserved."))
        storageStatus.font = .systemFont(ofSize: 11); storageStatus.textColor = .secondaryLabelColor
        add(storageStatus)
        let clear = NSButton(title: "Clear History…", target: self, action: #selector(clearHistory))
        clear.bezelStyle = .rounded; add(clear)

        section("Activity descriptions")
        add(label("Existing tool titles appear automatically for connected computer-use tools, with no extra generated text. Expand a step in Activity to see its actions."))
        add(narration)
        narration.setAccessibilityLabel("Additional agent narration")
        add(label("Off by default. Adds an optional explanation to the agent’s existing tool call; this can use extra tokens and time. Descriptions may contain task details and follow your local history settings."))
        add(label("Applies when the client refreshes its tools. Reconnect its computer-use integration if the change does not appear."))

        section("Detection")
        add(helper)
        add(label("Detects sessions reported by the shared OpenAI helper, including use outside T3. This signal does not expose the target app, action, or thread."))
        add(input)
        add(label("Requires macOS Input Monitoring. Detects some posted clicks, keys, and scrolls; assistive tools can also generate them. It cannot see all screen reads, Accessibility calls, or browser automation."))
        let permission = NSButton(title: "Input Monitoring Settings…", target: self, action: #selector(openInputSettings))
        permission.bezelStyle = .rounded; add(permission)
        detectorStatus.font = .systemFont(ofSize: 11); detectorStatus.textColor = .secondaryLabelColor
        add(detectorStatus)
        add(label("Stop controls apply only to integrated tools. Observed activity cannot be stopped here. Thread attribution appears only when an integration supplies it."))

        section("General")
        add(dot); add(openActivity); add(login)
        loginStatus.font = .systemFont(ofSize: 11); loginStatus.textColor = .secondaryLabelColor
        add(loginStatus)
        for button in [history, helper, input, dot, openActivity, narration] {
            button.target = self; button.action = #selector(changed(_:))
        }
        login.target = self; login.action = #selector(loginChanged)
        retention.target = self; retention.action = #selector(changed(_:))
        stack.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
        ])
        for view in stack.arrangedSubviews where view is NSTextField {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        content.layoutSubtreeIfNeeded()
        let height = max(700, stack.fittingSize.height + 44)
        content.setFrameSize(NSSize(width: 650, height: height))
        let available = (NSScreen.main?.visibleFrame.height ?? 900) - 80
        window?.setContentSize(NSSize(width: 650, height: min(height, available)))
    }

    private func refresh() {
        history.state = settings.saveHistory ? .on : .off
        retention.selectItem(withTag: settings.retentionDays); retention.isEnabled = settings.saveHistory
        helper.state = settings.detectOpenAI ? .on : .off
        input.state = settings.detectInput ? .on : .off
        dot.state = settings.showActivityDot ? .on : .off
        openActivity.state = settings.openActivityOnLaunch ? .on : .off
        narration.state = settings.additionalNarration ? .on : .off
        login.state = !isExample && SMAppService.mainApp.status == .enabled ? .on : .off
        loginStatus.stringValue = !isExample && SMAppService.mainApp.status == .requiresApproval ? "Allow Computer Use Monitor in macOS Login Items to finish setup." : ""
    }

    @objc private func changed(_ sender: AnyObject) {
        if sender === history, history.state == .off, settings.saveHistory {
            let alert = NSAlert()
            alert.messageText = "Stop saving history?"
            alert.informativeText = "Saved history will be erased from this Mac. Activity visible now will remain in memory until you quit."
            alert.addButton(withTitle: "Stop Saving & Erase"); alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { refresh(); return }
        }
        if sender === history { settings.saveHistory = history.state == .on }
        settings.retentionDays = retention.selectedItem?.tag ?? 30
        settings.detectOpenAI = helper.state == .on; settings.detectInput = input.state == .on
        settings.showActivityDot = dot.state == .on; settings.openActivityOnLaunch = openActivity.state == .on
        settings.additionalNarration = narration.state == .on
        if sender === input, settings.detectInput, !isExample, !CGPreflightListenEventAccess() {
            _ = CGRequestListenEventAccess()
        }
        onChange(); refresh()
    }

    @objc private func loginChanged() {
        guard !isExample else { refresh(); return }
        do {
            if login.state == .on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            let alert = NSAlert(); alert.messageText = "Couldn’t update login settings"; alert.informativeText = error.localizedDescription; alert.runModal()
        }
        refresh()
    }
    @objc private func clearHistory() { onClear() }
    @objc private func openInputSettings() {
        guard !isExample else { return }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
    }

    static func selfTest() {
        let suite = "local.accessbar.settings-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = MonitorSettings(defaults)
        var changes = 0
        let controller = SettingsWindowController(settings: settings, isExample: true, onChange: { changes += 1 }, onClear: {})
        precondition(!settings.additionalNarration && controller.narration.state == .off)
        controller.narration.state = .on; controller.changed(controller.narration)
        precondition(settings.additionalNarration && changes == 1)
        precondition(MonitorSettings(defaults).additionalNarration)
        controller.narration.state = .off; controller.changed(controller.narration)
        precondition(!settings.additionalNarration && changes == 2)
        precondition(controller.window!.contentView!.bounds.height <= (NSScreen.main?.visibleFrame.height ?? 900) - 80)
        let blocked = SettingsWindowController(settings: settings, isExample: true, onChange: {
            settings.saveHistory = false
        }, onClear: {})
        settings.saveHistory = false
        blocked.refresh()
        blocked.history.state = .on
        blocked.changed(blocked.history)
        precondition(!settings.saveHistory && blocked.history.state == .off)
        print("PASS: narration toggle default, persistence, callbacks, scrollable settings sizing, and rejected history enable")
    }
}

private final class SettingsContentView: NSView {
    override var isFlipped: Bool { true }
}
