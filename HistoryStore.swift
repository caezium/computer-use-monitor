import Foundation
import SQLite3

struct MonitorSettings {
    private let defaults: UserDefaults
    init(_ defaults: UserDefaults) {
        self.defaults = defaults
        defaults.register(defaults: ["saveHistory": true, "retentionDays": 30,
                                    "detectOpenAI": true, "detectInput": false,
                                    "showActivityDot": true, "openActivityOnLaunch": false, "additionalNarration": false])
    }
    var saveHistory: Bool {
        get { defaults.bool(forKey: "saveHistory") }
        nonmutating set {
            // Record the erase intent before storing the preference that triggered it.
            if !newValue && saveHistory { historyErasePending = true }
            defaults.set(newValue, forKey: "saveHistory")
        }
    }
    var historyErasePending: Bool {
        get { defaults.bool(forKey: "historyErasePending") }
        nonmutating set { defaults.set(newValue, forKey: "historyErasePending") }
    }
    var retentionDays: Int { get { defaults.integer(forKey: "retentionDays") } nonmutating set { defaults.set(newValue, forKey: "retentionDays") } }
    var detectOpenAI: Bool { get { defaults.bool(forKey: "detectOpenAI") } nonmutating set { defaults.set(newValue, forKey: "detectOpenAI") } }
    var detectInput: Bool { get { defaults.bool(forKey: "detectInput") } nonmutating set { defaults.set(newValue, forKey: "detectInput") } }
    var showActivityDot: Bool { get { defaults.bool(forKey: "showActivityDot") } nonmutating set { defaults.set(newValue, forKey: "showActivityDot") } }
    var openActivityOnLaunch: Bool { get { defaults.bool(forKey: "openActivityOnLaunch") } nonmutating set { defaults.set(newValue, forKey: "openActivityOnLaunch") } }
    var additionalNarration: Bool { get { defaults.bool(forKey: "additionalNarration") } nonmutating set { defaults.set(newValue, forKey: "additionalNarration") } }
    var historyDescription: String {
        saveHistory ? (retentionDays == 0 ? "Saved locally · Until cleared" : "Saved locally · \(retentionDays) days") : "Not saved · Cleared on quit"
    }
}

final class HistoryStore {
    static let maximumEvents = 10_000
    static let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/AccessBar")
    private var database: OpaquePointer?
    let url: URL

    init(directory: URL = HistoryStore.directory) throws {
        url = directory.appendingPathComponent("history.sqlite")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else { throw failure() }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            sqlite3_busy_timeout(database, 500)
            try execute("PRAGMA journal_mode=DELETE; PRAGMA secure_delete=ON; PRAGMA synchronous=FULL;")
            try execute("CREATE TABLE IF NOT EXISTS events (id TEXT PRIMARY KEY, started REAL NOT NULL, ended REAL, payload TEXT NOT NULL)")
            try execute("CREATE INDEX IF NOT EXISTS events_started ON events(started)")
        } catch {
            if let database { sqlite3_close(database) }
            database = nil
            throw error
        }
    }

    deinit { if let database { sqlite3_close(database) } }

    private func failure() -> NSError {
        NSError(domain: "ComputerUseMonitor.History", code: 1,
                userInfo: [NSLocalizedDescriptionKey: database.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open history"])
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    func save(_ event: AccessEvent) throws {
        let json = String(data: try JSONEncoder().encode(event), encoding: .utf8)!
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "INSERT OR REPLACE INTO events VALUES (?, ?, ?, ?)", -1, &statement, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, event.id, -1, transient)
        sqlite3_bind_double(statement, 2, event.started.timeIntervalSince1970)
        if let ended = event.ended { sqlite3_bind_double(statement, 3, ended.timeIntervalSince1970) }
        else { sqlite3_bind_null(statement, 3) }
        sqlite3_bind_text(statement, 4, json, -1, transient)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
    }

    func load() throws -> [AccessEvent] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT payload FROM events ORDER BY started", -1, &statement, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(statement) }
        var events: [AccessEvent] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { throw failure() }
            events.append(try JSONDecoder().decode(AccessEvent.self, from: Data(String(cString: text).utf8)))
        }
        return events
    }

    func prune(days: Int, now: Date = Date()) throws {
        if days > 0 {
            let cutoff = now.addingTimeInterval(-Double(days) * 86400).timeIntervalSince1970
            try execute("DELETE FROM events WHERE ended IS NOT NULL AND started < \(cutoff)")
        }
        // In-progress actions survive retention and remain available to the stop controls.
        try execute("DELETE FROM events WHERE ended IS NOT NULL AND id NOT IN (SELECT id FROM events ORDER BY started DESC LIMIT \(Self.maximumEvents))")
    }

    func clear(completedOnly: Bool = false) throws {
        try execute(completedOnly ? "DELETE FROM events WHERE ended IS NOT NULL" : "DELETE FROM events")
    }

    static func eraseUnreadableStorage() throws {
        for name in ["history.sqlite", "history.sqlite-journal"] {
            let file = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
    }

    static func selfTest() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("monitor-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let date = Date()
        var event = AccessEvent(id: "restart", appKey: "example", appName: "Example", icon: nil,
                                action: "Reading", source: "Example tool", thread: "example-thread", started: date)
        event.threadTitle = "Example task"
        event.stepID = "example-step"
        event.stepTitle = "Read the sample heading"
        event.narration = "Check how the document is organized"
        do { let store = try HistoryStore(directory: directory); try store.save(event) }
        let reopened = try HistoryStore(directory: directory)
        let loaded = try reopened.load()
        precondition(loaded.count == 1 && loaded[0].threadTitle == "Example task" && loaded[0].ended == nil)
        precondition(loaded[0].stepID == event.stepID && loaded[0].stepTitle == event.stepTitle && loaded[0].narration == event.narration)
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as! [String: Any]
        for key in ["stepID", "stepTitle", "narration"] { legacy.removeValue(forKey: key) }
        let restored = try JSONDecoder().decode(AccessEvent.self, from: JSONSerialization.data(withJSONObject: legacy))
        precondition(restored.stepID == nil && restored.stepTitle == nil && restored.narration == nil)
        event.ended = date; event.success = true; try reopened.save(event)
        precondition(try! reopened.load().count == 1)
        var old = AccessEvent(id: "old", appKey: "example", appName: "Example", icon: nil,
                              action: "Reading", source: "Example", thread: "", started: date.addingTimeInterval(-40 * 86400))
        try reopened.save(old)
        try reopened.prune(days: 30, now: date)
        precondition(try! reopened.load().count == 2)
        old.ended = date; try reopened.save(old); try reopened.prune(days: 30, now: date)
        precondition(try! reopened.load().count == 1)
        try reopened.clear()
        precondition(try! reopened.load().isEmpty)
        let attributes = try FileManager.default.attributesOfItem(atPath: reopened.url.path)
        precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        print("PASS: durable history, upserts, retention, active preservation, erasure, and private file permissions")
        print("PASS: persisted task descriptions and backward-compatible history decoding")
    }
}
