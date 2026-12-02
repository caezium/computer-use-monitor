import AppKit

enum MonitorIdentity {
    static let name = "Computer Use Monitor"
}

struct ActivityItem {
    let event: AccessEvent
    let threadTitle: String
    let threadURL: URL?

    var result: String {
        if event.blocked { return "Blocked" }
        if event.interrupted { return "Interrupted" }
        if event.origin == .openAI { return event.ended == nil ? "Session active" : "Observed" }
        if event.origin == .systemInput { return "Observed" }
        if event.ended == nil { return "In progress" }
        return event.success.map { $0 ? "Completed" : "Failed" } ?? "Unknown"
    }

    var searchableText: String {
        [event.appName, event.action, event.source, event.origin.label, threadTitle, event.thread, result,
         event.stepTitle ?? "", event.narration ?? ""].joined(separator: " ")
    }
}

private final class ActivityNode: NSObject {
    let id: String
    let items: [ActivityItem]
    let children: [ActivityNode]
    init(id: String, items: [ActivityItem], children: [ActivityNode] = []) {
        self.id = id; self.items = items; self.children = children
    }
    var isStep: Bool { !children.isEmpty }
    var item: ActivityItem { items[0] }
    var active: Bool { items.contains { $0.event.ended == nil } }
    var started: Date { items.map { $0.event.started }.min()! }
    var latestStarted: Date { items.map { $0.event.started }.max()! }
    var canStop: Bool { Set(items.map { $0.event.appKey }).count == 1 && items.allSatisfy { $0.event.canStop } }
    var title: String { item.event.stepTitle ?? item.event.narration ?? item.event.appName }
    var result: String {
        guard isStep else { return item.result }
        if active { return "In progress" }
        if items.contains(where: { $0.event.blocked }) { return "Action blocked" }
        if items.contains(where: { $0.event.interrupted }) { return "Interrupted" }
        if items.contains(where: { $0.event.success == false }) { return "Action failed" }
        return items.allSatisfy { $0.event.success == true } ? "Actions returned" : "Outcome unknown"
    }
    static func roots(from items: [ActivityItem]) -> [ActivityNode] {
        var groups: [String: [ActivityItem]] = [:]
        var roots: [ActivityNode] = []
        for item in items {
            let event = item.event
            if event.origin == .integration, let step = event.stepID, event.stepTitle != nil || event.narration != nil {
                // Equal captions must never merge unrelated invocations or threads.
                let key = "step:\(event.source)\u{0}\(event.thread)\u{0}\(step)"
                groups[key, default: []].append(item)
            } else { roots.append(ActivityNode(id: "event:\(event.id)", items: [item])) }
        }
        for (id, group) in groups {
            let ordered = group.sorted { $0.event.started < $1.event.started }
            roots.append(ActivityNode(id: id, items: ordered,
                children: ordered.map { ActivityNode(id: "event:\($0.event.id)", items: [$0]) }))
        }
        return roots.sorted {
            if $0.active != $1.active { return $0.active }
            if $0.latestStarted != $1.latestStarted { return $0.latestStarted > $1.latestStarted }
            return $0.id < $1.id
        }
    }
}

final class ActivityWindowController: NSWindowController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate {
    private let table = NSOutlineView()
    private let search = NSSearchField()
    private let filter = NSSegmentedControl(labels: ["All activity", "In progress"], trackingMode: .selectOne, target: nil, action: nil)
    private let subtitle = NSTextField(labelWithString: "")
    private let pause = NSButton(title: "Stop Monitored Access", target: nil, action: nil)
    private let clear = NSButton(title: "Clear History", target: nil, action: nil)
    private let openThread = NSButton(title: "Open Thread", target: nil, action: nil)
    private let stopApp = NSButton(title: "Stop App Access", target: nil, action: nil)
    private let selectionInfo = NSTextField(wrappingLabelWithString: "Select a step or action to see its details.")
    private let historyInfo = NSTextField(labelWithString: "")
    private let emptyTitle = NSTextField(labelWithString: "No computer-use activity yet")
    private let emptyDetail = NSTextField(labelWithString: "Connected tools will appear here when they access an app.")
    private let emptyState = NSStackView()
    private var items: [ActivityItem] = []
    private var visible: [ActivityItem] = []
    private var roots: [ActivityNode] = []
    private var blockedApps = Set<String>()
    private var signature = ""
    private let onTogglePause: () -> Void
    private let onToggleApp: (String) -> Void
    private let onOpenThread: (URL) -> Void
    private let onClear: () -> Void
    private let onSettings: () -> Void
    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMdjmm")
        return formatter
    }()
    private let detailFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        return formatter
    }()

    init(onTogglePause: @escaping () -> Void, onToggleApp: @escaping (String) -> Void,
         onOpenThread: @escaping (URL) -> Void, onClear: @escaping () -> Void, onSettings: @escaping () -> Void = {}, saveFrame: Bool = true) {
        self.onTogglePause = onTogglePause
        self.onToggleApp = onToggleApp
        self.onOpenThread = onOpenThread
        self.onClear = onClear
        self.onSettings = onSettings
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = MonitorIdentity.name
        window.minSize = NSSize(width: 760, height: 430)
        window.isReleasedWhenClosed = false
        window.center()
        if saveFrame { window.setFrameAutosaveName("AccessBar.Activity") }
        super.init(window: window)
        buildContent()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func update(items: [ActivityItem], paused: Bool, blockedApps: Set<String>, sessions: Int, historySummary: String = "Example activity") {
        self.items = items
        self.blockedApps = blockedApps
        let active = items.filter { $0.event.ended == nil }.count
        let state = active > 0 ? "\(active) active item\(active == 1 ? "" : "s")" : "No activity detected"
        subtitle.stringValue = "\(state) · \(paused ? "Integrated tools paused" : "\(sessions) integrated session\(sessions == 1 ? "" : "s")")"
        pause.title = paused ? "Resume Integrated Access" : "Stop Integrated Access"
        clear.isEnabled = items.contains { $0.event.ended != nil }
        let nextSignature = items.map { "\($0.event.id)|\($0.result)|\($0.threadTitle)|\($0.threadURL?.absoluteString ?? "")|\($0.event.stepID ?? "")|\($0.event.stepTitle ?? "")|\($0.event.narration ?? "")" }.joined(separator: "\n")
        if nextSignature != signature {
            signature = nextSignature
            applyFilter()
        } else {
            refreshSelection()
        }
        historyInfo.stringValue = "\(items.count) item\(items.count == 1 ? "" : "s") · \(historySummary)"
    }

    private func buildContent() {
        guard let content = window?.contentView else { return }
        let title = NSTextField(labelWithString: "Activity")
        title.font = .systemFont(ofSize: 24, weight: .semibold)
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        let heading = NSStackView(views: [title, subtitle])
        heading.orientation = .vertical
        heading.alignment = .leading
        heading.spacing = 5
        pause.bezelStyle = .rounded
        pause.target = self
        pause.action = #selector(togglePause)
        pause.toolTip = "Stops new requests from integrated tools. Observed sources remain active; requests already sent may still finish."
        let header = NSStackView(views: [heading, NSView(), pause])
        header.alignment = .centerY

        search.placeholderString = "Search steps, apps, or threads"
        search.delegate = self
        search.sendsSearchStringImmediately = true
        search.setAccessibilityLabel("Search activity")
        filter.selectedSegment = 0
        filter.target = self
        filter.action = #selector(filterChanged)
        filter.setAccessibilityLabel("Activity filter")
        clear.bezelStyle = .rounded
        clear.target = self
        clear.action = #selector(clearHistory)
        clear.toolTip = "Clears completed, failed, interrupted, and blocked actions. In-progress actions remain visible."
        let controls = NSStackView(views: [search, filter, clear])
        controls.spacing = 10
        search.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true

        let columns: [(String, String, CGFloat, CGFloat)] = [
            ("app", "Step / application & action", 290, 190),
            ("thread", "Thread & source", 250, 160),
            ("result", "Action result", 140, 120),
            ("time", "Started", 125, 110),
        ]
        for (id, title, width, minimum) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = minimum
            column.resizingMask = id == "app" || id == "thread" ? [.autoresizingMask, .userResizingMask] : [.userResizingMask]
            table.addTableColumn(column)
        }
        table.delegate = self
        table.dataSource = self
        table.outlineTableColumn = table.tableColumns.first
        table.indentationPerLevel = 16
        table.rowHeight = 56
        table.intercellSpacing = NSSize(width: 12, height: 0)
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.style = .inset
        table.target = self
        table.doubleAction = #selector(activateSelection)
        table.setAccessibilityLabel("Computer-use activity")
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table

        emptyTitle.font = .systemFont(ofSize: 16, weight: .semibold)
        emptyDetail.textColor = .secondaryLabelColor
        emptyDetail.font = .systemFont(ofSize: 12)
        emptyState.orientation = .vertical
        emptyState.spacing = 9
        emptyState.addArrangedSubview(emptyTitle)
        emptyState.addArrangedSubview(emptyDetail)

        for button in [openThread, stopApp] { button.bezelStyle = .rounded; button.target = self; button.isEnabled = false }
        openThread.action = #selector(openSelectedThread)
        stopApp.action = #selector(toggleSelectedApp)
        stopApp.toolTip = "Blocks new requests to this app across connected sessions."
        let settings = NSButton(title: "Settings…", target: self, action: #selector(showSettings))
        settings.bezelStyle = .rounded
        let actions = NSStackView(views: [openThread, stopApp, NSView(), settings])
        actions.spacing = 8
        selectionInfo.font = .systemFont(ofSize: 12)
        selectionInfo.textColor = .secondaryLabelColor
        selectionInfo.lineBreakMode = .byWordWrapping
        selectionInfo.setContentCompressionResistancePriority(.required, for: .vertical)
        selectionInfo.isSelectable = true
        historyInfo.font = .systemFont(ofSize: 11)
        historyInfo.textColor = .tertiaryLabelColor
        let coverage = NSTextField(labelWithString: "Integrated tools + observed signals")
        coverage.font = .systemFont(ofSize: 11)
        coverage.textColor = .secondaryLabelColor
        coverage.toolTip = "Coverage varies by source. Some automation is not observable. Only integrated tools support stop controls; details are in Settings."
        let footer = NSStackView(views: [historyInfo, NSView(), coverage])

        for view in [header, controls, scroll, emptyState, actions, selectionInfo, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            controls.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 19),
            controls.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 14),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            scroll.bottomAnchor.constraint(equalTo: actions.topAnchor, constant: -14),
            emptyState.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            actions.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            actions.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            actions.bottomAnchor.constraint(equalTo: selectionInfo.topAnchor, constant: -9),
            selectionInfo.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            selectionInfo.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            selectionInfo.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -15),
            footer.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
        applyFilter()
    }

    private func applyFilter() {
        let selectedID = selectedNode?.id
        let expanded = Set(roots.filter { table.isItemExpanded($0) }.map(\.id))
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        visible = items.filter {
            (filter.selectedSegment != 1 || $0.event.ended == nil)
                && (query.isEmpty || $0.searchableText.localizedCaseInsensitiveContains(query))
        }.sorted {
            if ($0.event.ended == nil) != ($1.event.ended == nil) { return $0.event.ended == nil }
            return $0.event.started > $1.event.started
        }
        roots = ActivityNode.roots(from: visible)
        table.reloadData()
        for root in roots where expanded.contains(root.id) { table.expandItem(root) }
        if let selectedID, let row = (0..<table.numberOfRows).first(where: { (table.item(atRow: $0) as? ActivityNode)?.id == selectedID }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else { table.deselectAll(nil) }
        emptyState.isHidden = !visible.isEmpty
        if !query.isEmpty {
            emptyTitle.stringValue = "No matching activity"
            emptyDetail.stringValue = "Try a step description, app name, thread title, or action."
        } else if filter.selectedSegment == 1 {
            emptyTitle.stringValue = "No activity in progress"
            emptyDetail.stringValue = "Past actions and observations are available under All activity."
        } else {
            emptyTitle.stringValue = "No computer-use activity yet"
            emptyDetail.stringValue = "Integrated tools and supported activity signals will appear here."
        }
        refreshSelection()
    }

    private var selectedNode: ActivityNode? { table.item(atRow: table.selectedRow) as? ActivityNode }
    private var selectedItem: ActivityItem? { selectedNode?.item }

    func selectEvent(id: String) {
        if let parent = roots.first(where: { $0.isStep && $0.items.contains { $0.event.id == id } }) { table.expandItem(parent) }
        if let row = (0..<table.numberOfRows).first(where: {
            guard let node = table.item(atRow: $0) as? ActivityNode else { return false }
            return !node.isStep && node.item.event.id == id
        }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
    }

    private func refreshSelection() {
        guard let node = selectedNode else {
            openThread.isEnabled = false
            stopApp.isEnabled = false
            stopApp.title = "Stop App Access"
            selectionInfo.stringValue = "Select a step or action to see its details."
            selectionInfo.toolTip = nil
            return
        }
        let item = node.item
        openThread.isEnabled = item.threadURL != nil
        let stopped = blockedApps.contains(item.event.appKey)
        stopApp.isEnabled = node.canStop
        stopApp.title = !node.canStop ? (node.isStep ? "Select an Action" : "Stop Unavailable") : stopped ? "Resume App Access" : "Stop App Access"
        stopApp.toolTip = node.canStop ? "\(stopped ? "Resume" : "Stop") new requests to \(item.event.appName) through integrated tools." : node.isStep ? "Expand this step to stop access to a particular app." : "This source reports activity but does not expose a stop control."
        let duration = max(0, (item.event.ended ?? Date()).timeIntervalSince(item.event.started))
        let elapsed = duration < 1 ? "\(Int(duration * 1000)) ms" : String(format: "%.1f s", duration)
        let interrupted = item.event.interrupted ? " · Monitoring ended before completion was confirmed" : ""
        let blocked = item.event.blocked ? " · Request was prevented from reaching the app" : ""
        let observation = item.event.origin != .integration ? " · Observation only" : ""
        var details: [String] = []
        if let title = item.event.stepTitle { details.append("Agent-reported task: \(title)") }
        if let narration = item.event.narration { details.append("Additional narration: \(narration)") }
        if node.isStep {
            details.append("\(node.items.count) recorded action\(node.items.count == 1 ? "" : "s") · \(node.result) · Task outcome is not verified")
        } else {
            details.append("\(item.result) · \(detailFormatter.string(from: item.event.started)) · \(elapsed)\(interrupted)\(blocked)\(observation)")
        }
        selectionInfo.stringValue = details.joined(separator: "\n")
        selectionInfo.toolTip = "\(item.event.appName) · \(item.event.action)\n\(item.event.source) · \(item.event.origin.label)\n\(item.threadTitle)\n\(selectionInfo.stringValue)\n\(item.event.detail)"
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? ActivityNode)?.children.count ?? roots.count
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let node = item as? ActivityNode { return node.children[index] }
        return roots[index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? ActivityNode)?.isStep == true }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item object: Any) -> NSView? {
        guard let node = object as? ActivityNode, let column = tableColumn?.identifier.rawValue else { return nil }
        let item = node.item
        switch column {
        case "app":
            if node.isStep {
                let apps = Array(Set(node.items.map { $0.event.appName })).sorted().joined(separator: ", ")
                let cell = ActivityCell(primary: node.title, secondary: "\(apps) · \(node.items.count) action\(node.items.count == 1 ? "" : "s")", image: nil)
                cell.toolTip = "Agent-reported task: \(node.title)"
                return cell
            }
            return ActivityCell(primary: item.event.appName, secondary: item.event.action,
                                image: item.event.icon ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil))
        case "thread":
            return ActivityCell(primary: item.threadTitle, secondary: "\(item.event.source) · \(node.isStep ? "Agent-reported" : item.event.origin == .integration ? "Integrated" : "Observed")", image: nil)
        default:
            let field = NSTextField(labelWithString: column == "result" ? node.result : timeFormatter.string(from: node.started))
            field.font = .systemFont(ofSize: 12, weight: column == "result" && node.active ? .medium : .regular)
            field.textColor = column == "result" && node.active ? .controlAccentColor : .secondaryLabelColor
            field.lineBreakMode = .byTruncatingTail
            let cell = NSView()
            field.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(field)
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) { refreshSelection() }
    func controlTextDidChange(_ notification: Notification) { applyFilter() }
    @objc private func filterChanged() { applyFilter() }
    @objc private func togglePause() { onTogglePause() }
    @objc private func clearHistory() { onClear() }
    @objc private func showSettings() { onSettings() }
    @objc private func toggleSelectedApp() { if let node = selectedNode, node.canStop { onToggleApp(node.item.event.appKey) } }
    @objc private func openSelectedThread() { if let url = selectedItem?.threadURL { onOpenThread(url) } }
    @objc private func activateSelection() {
        guard let node = selectedNode else { return }
        if node.isStep {
            if table.isItemExpanded(node) { table.collapseItem(node) } else { table.expandItem(node) }
        } else { openSelectedThread() }
    }

    static func selfTest() {
        var pauseToggles = 0, clears = 0
        var toggledApp: String?, openedURL: URL?
        let controller = ActivityWindowController(
            onTogglePause: { pauseToggles += 1 }, onToggleApp: { toggledApp = $0 },
            onOpenThread: { openedURL = $0 }, onClear: { clears += 1 }, saveFrame: false)
        let started = Date(timeIntervalSince1970: 1_000)
        let threadURL = URL(string: "t3code://threads/test/thread")!
        let active = AccessEvent(id: "active", appKey: "example.one", appName: "Example One", icon: nil,
            action: "Reading", source: "Test source", thread: "thread-one", started: started)
        var complete = AccessEvent(id: "complete", appKey: "example.two", appName: "Example Two", icon: nil,
            action: "Clicking", source: "Test source", thread: "thread-two", started: started.addingTimeInterval(10))
        complete.ended = started.addingTimeInterval(11); complete.success = true
        let activeItem = ActivityItem(event: active, threadTitle: "First thread", threadURL: threadURL)
        let completedItem = ActivityItem(event: complete, threadTitle: "Second thread", threadURL: nil)
        controller.update(items: [activeItem, completedItem], paused: false, blockedApps: [], sessions: 1)
        precondition(controller.visible.map { $0.event.id } == ["active", "complete"])
        controller.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        precondition(controller.openThread.isEnabled && controller.stopApp.isEnabled)
        controller.openSelectedThread(); controller.toggleSelectedApp()
        precondition(openedURL == threadURL && toggledApp == "example.one")

        var finished = active; finished.ended = started.addingTimeInterval(2); finished.success = true
        let finishedItem = ActivityItem(event: finished, threadTitle: "First thread", threadURL: threadURL)
        controller.update(items: [finishedItem, completedItem], paused: true, blockedApps: ["example.one"], sessions: 1)
        precondition(controller.selectedItem?.event.id == "active" && controller.table.selectedRow == 1)
        precondition(controller.stopApp.title == "Resume App Access" && controller.pause.title == "Resume Integrated Access")
        controller.search.stringValue = "second THREAD"; controller.applyFilter()
        precondition(controller.visible.map { $0.event.id } == ["complete"])
        precondition(!controller.openThread.isEnabled && !controller.stopApp.isEnabled)
        controller.search.stringValue = ""; controller.filter.selectedSegment = 1; controller.applyFilter()
        precondition(controller.visible.isEmpty && !controller.emptyState.isHidden)
        controller.update(items: [activeItem, completedItem], paused: false, blockedApps: [], sessions: 1)
        precondition(controller.visible.map { $0.event.id } == ["active"])
        controller.togglePause(); controller.clearHistory()
        precondition(pauseToggles == 1 && clears == 1)

        var blocked = finished; blocked.blocked = true
        var interrupted = finished; interrupted.interrupted = true; interrupted.success = nil
        precondition(ActivityItem(event: blocked, threadTitle: "", threadURL: nil).result == "Blocked")
        precondition(ActivityItem(event: interrupted, threadTitle: "", threadURL: nil).result == "Interrupted")
        var observed = active; observed.origin = .openAI
        let observedItem = ActivityItem(event: observed, threadTitle: "Thread unavailable", threadURL: nil)
        controller.update(items: [observedItem], paused: false, blockedApps: [], sessions: 0)
        controller.selectEvent(id: "active")
        precondition(!controller.stopApp.isEnabled && !controller.openThread.isEnabled)
        precondition(observedItem.result == "Session active")
        toggledApp = nil; controller.toggleSelectedApp(); precondition(toggledApp == nil)
        func described(_ id: String, app: String, step: String, thread: String = "example-thread") -> ActivityItem {
            var event = AccessEvent(id: id, appKey: app, appName: app, action: "Reading", source: "Example tool", thread: thread, started: started)
            event.stepID = step; event.stepTitle = "Compare the examples"; event.narration = "Check their headings"
            event.ended = started.addingTimeInterval(1); event.success = true
            return ActivityItem(event: event, threadTitle: "Example task", threadURL: threadURL)
        }
        let one = described("one", app: "example.one", step: "first")
        let two = described("two", app: "example.two", step: "first")
        let separate = described("three", app: "example.one", step: "second")
        let anotherThread = described("four", app: "example.one", step: "first", thread: "another-thread")
        controller.filter.selectedSegment = 0
        controller.update(items: [one, two, separate, anotherThread], paused: false, blockedApps: [], sessions: 1)
        precondition(controller.roots.count == 3 && controller.table.numberOfRows == 3)
        let group = controller.roots.first { $0.children.count == 2 }!
        precondition(group.result == "Actions returned")
        controller.table.selectRowIndexes(IndexSet(integer: controller.table.row(forItem: group)), byExtendingSelection: false)
        precondition(!controller.stopApp.isEnabled && controller.selectionInfo.stringValue.contains("Task outcome is not verified"))
        controller.selectEvent(id: "two")
        precondition(controller.table.isItemExpanded(group) && controller.selectedItem?.event.id == "two")
        controller.toggleSelectedApp(); precondition(toggledApp == "example.two")
        precondition(controller.selectionInfo.stringValue.contains("Check their headings"))
        controller.search.stringValue = "headings"; controller.applyFilter()
        precondition(controller.visible.count == 4 && controller.selectedItem?.event.id == "two")
        precondition(controller.table.isItemExpanded(controller.roots.first { $0.children.count == 2 }!))
        print("PASS: expandable steps, invocation/thread isolation, narration search, stable selection, and scoped stop controls")
        print("PASS: activity filtering, live ordering, selection stability, thread/app controls, and result states")
    }
}

private final class ActivityCell: NSTableCellView {
    init(primary: String, secondary: String, image: NSImage?) {
        super.init(frame: .zero)
        let title = NSTextField(labelWithString: primary)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        let detail = NSTextField(labelWithString: secondary)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        let labels = NSStackView(views: [title, detail])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 4
        let row = NSStackView()
        row.spacing = 10
        if let image {
            let icon = NSImageView(image: image)
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.widthAnchor.constraint(equalToConstant: 28).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 28).isActive = true
            row.addArrangedSubview(icon)
        }
        row.addArrangedSubview(labels)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            title.widthAnchor.constraint(equalTo: labels.widthAnchor),
            detail.widthAnchor.constraint(equalTo: labels.widthAnchor),
        ])
        textField = title
        toolTip = "\(primary)\n\(secondary)"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
}
