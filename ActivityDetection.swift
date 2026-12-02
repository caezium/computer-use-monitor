import AppKit
import CoreGraphics

enum ActivityOrigin: String, Codable {
    case integration, openAI, systemInput
    var label: String {
        switch self {
        case .integration: return "Integrated tool"
        case .openAI: return "Shared OpenAI signal"
        case .systemInput: return "System input signal"
        }
    }
}

final class ActivityDetection {
    var onEvent: ((AccessEvent) -> Void)?
    var onEnd: ((String, Bool) -> Void)?
    private var observer: NSObjectProtocol?
    private var helperSessions: [Int32: String] = [:]
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var recentInput: [String: Date] = [:]
    private(set) var inputStatus = "Off"
    private(set) var helperStatus = "Off"

    func configure(openAI: Bool, input: Bool) {
        if openAI && observer == nil {
            helperStatus = "Listening for shared helper activity"
            observer = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.openai.codex.computer-use.status-item-state-changed"),
                object: nil, queue: .main) { [weak self] note in
                    guard let data = note.userInfo,
                          let pid = (data["processIdentifier"] as? NSNumber)?.int32Value,
                          let active = data["computerUseActive"] as? Bool,
                          NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.openai.sky.CUAService" else { return }
                    self?.helperChanged(pid: pid, active: active)
                }
        } else if !openAI, let observer {
            DistributedNotificationCenter.default().removeObserver(observer)
            self.observer = nil
            helperStatus = "Off"
            for id in helperSessions.values { onEnd?(id, true) }
            helperSessions.removeAll()
        }
        if !input { stopInput(); inputStatus = "Off"; return }
        guard tap == nil else { return }
        guard CGPreflightListenEventAccess() else { inputStatus = "Input Monitoring permission required"; return }
        let types: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel, .leftMouseDragged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        tap = CGEvent.tapCreate(tap: .cgAnnotatedSessionEventTap, place: .tailAppendEventTap,
            options: .listenOnly, eventsOfInterest: mask, callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let detector = Unmanaged<ActivityDetection>.fromOpaque(context).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = detector.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                    return Unmanaged.passUnretained(event)
                }
                // Read only event kind and process IDs, never keys, text, coordinates, or screen contents.
                let source = Int32(clamping: event.getIntegerValueField(.eventSourceUnixProcessID))
                let target = Int32(clamping: event.getIntegerValueField(.eventTargetUnixProcessID))
                DispatchQueue.main.async { [weak detector] in
                    guard let detector, detector.tap != nil else { return }
                    detector.inputObserved(type: type, sourcePID: source, targetPID: target)
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { inputStatus = "Unavailable · check Input Monitoring permission"; return }
        tapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        inputStatus = "Listening · posted input only"
    }

    func checkProcesses() {
        for (pid, id) in helperSessions where NSRunningApplication(processIdentifier: pid)?.isTerminated != false {
            onEnd?(id, true); helperSessions.removeValue(forKey: pid)
        }
    }

    private func helperChanged(pid: Int32, active: Bool) {
        if active {
            guard helperSessions[pid] == nil else { return }
            let id = UUID().uuidString
            helperSessions[pid] = id
            var event = AccessEvent(id: id, appKey: "", appName: "Target app unknown", icon: nil,
                action: "Computer-use session", source: "OpenAI helper", thread: "", started: Date())
            event.origin = .openAI
            event.sourcePID = pid
            event.detail = "Shared helper reports an active session. Target app, individual actions, thread, and stop control are not exposed."
            onEvent?(event)
        } else if let id = helperSessions.removeValue(forKey: pid) { onEnd?(id, false) }
    }

    private func inputObserved(type: CGEventType, sourcePID: Int32, targetPID: Int32) {
        guard sourcePID > 0, sourcePID != getpid(), sourcePID != targetPID else { return }
        let source = NSRunningApplication(processIdentifier: sourcePID)
        let target = targetPID > 0 ? NSRunningApplication(processIdentifier: targetPID) : nil
        // Do not turn system event forwarding into a claim that an agent is controlling an app.
        if ["com.apple.WindowServer", "com.apple.loginwindow"].contains(source?.bundleIdentifier ?? "") { return }
        guard let action = Self.inputAction(type) else { return }
        let key = "\(sourcePID):\(targetPID):\(action)"
        let now = Date()
        if let last = recentInput[key], now.timeIntervalSince(last) < 1 { return }
        recentInput = recentInput.filter { now.timeIntervalSince($0.value) < 5 }
        recentInput[key] = now
        var event = AccessEvent(id: UUID().uuidString, appKey: target?.bundleIdentifier ?? "",
            appName: target?.localizedName ?? "Target app unknown", icon: target?.icon,
            action: action, source: source?.localizedName ?? "Process \(sourcePID)", thread: "", started: now, ended: now)
        event.origin = .systemInput; event.sourcePID = sourcePID
        event.detail = "Posted input observed; this may be automation, assistive software, or an input utility. No thread, action outcome, or stop control is available. Repeated inputs are grouped within one second."
        onEvent?(event)
    }

    static func inputAction(_ type: CGEventType) -> String? {
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: return "Posted click"
        case .keyDown: return "Posted key input"
        case .scrollWheel: return "Posted scroll"
        case .leftMouseDragged: return "Posted drag"
        default: return nil
        }
    }

    private func stopInput() {
        if let source = tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tapSource = nil; tap = nil
    }

    deinit {
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
        stopInput()
    }

    static func selfTest() {
        let detector = ActivityDetection()
        var events: [AccessEvent] = [], endings: [(String, Bool)] = []
        detector.onEvent = { events.append($0) }; detector.onEnd = { endings.append(($0, $1)) }
        detector.helperChanged(pid: 42, active: true); detector.helperChanged(pid: 42, active: true)
        precondition(events.count == 1 && !events[0].canStop && events[0].thread.isEmpty && events[0].appKey.isEmpty)
        detector.helperChanged(pid: 42, active: false)
        precondition(endings.count == 1 && endings[0].0 == events[0].id && !endings[0].1)
        precondition(inputAction(.keyDown) == "Posted key input" && inputAction(.mouseMoved) == nil)
        detector.inputObserved(type: .keyDown, sourcePID: 0, targetPID: 42)
        detector.inputObserved(type: .keyDown, sourcePID: getpid(), targetPID: 42)
        precondition(events.count == 1)
        detector.inputObserved(type: .keyDown, sourcePID: 1_000_001, targetPID: 1_000_002)
        detector.inputObserved(type: .keyDown, sourcePID: 1_000_001, targetPID: 1_000_002)
        precondition(events.count == 2 && events[1].origin == .systemInput && !events[1].canStop)
        precondition(events[1].success == nil && events[1].appKey.isEmpty && events[1].ended != nil)
        print("PASS: independent helper session lifecycle, unknown attribution, unavailable stop controls, and input filtering")
    }
}
