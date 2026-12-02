import Foundation
import SQLite3

struct ThreadIdentity {
    let title: String
    let url: URL?
}

final class ThreadResolver {
    private let home: URL
    private var cache: [String: (Date, ThreadIdentity?)] = [:]

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) { self.home = home }

    func resolve(_ nativeID: String) -> ThreadIdentity? {
        guard !nativeID.isEmpty else { return nil }
        if let (time, value) = cache[nativeID], Date().timeIntervalSince(time) < 15 { return value }
        let result = find(nativeID)
        cache[nativeID] = (Date(), result)
        return result
    }

    private func find(_ nativeID: String) -> ThreadIdentity? {
        for profile in ["userdata", "dev"] {
            let directory = home.appendingPathComponent(".t3/\(profile)")
            for file in ["statev2.sqlite", "state.sqlite"] {
                let path = directory.appendingPathComponent(file).path
                let queries = [
                    """
                    SELECT t.title, t.thread_id
                    FROM orchestration_v2_projection_provider_threads p
                    JOIN orchestration_v2_projection_threads t ON t.thread_id = p.thread_id
                    WHERE json_extract(p.payload_json, '$.nativeThreadRef.nativeId') = ?
                    LIMIT 1
                    """,
                    """
                    SELECT t.title, t.thread_id
                    FROM projection_thread_sessions s
                    JOIN projection_threads t ON t.thread_id = s.thread_id
                    WHERE s.provider_thread_id = ?
                    LIMIT 1
                    """,
                ]
                for query in queries {
                    guard let values = row(path: path, sql: query, value: nativeID), values.count == 2 else { continue }
                    let environment = (try? String(contentsOf: directory.appendingPathComponent("environment-id"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let url = environment.flatMap { Self.desktopURL(environmentID: $0, threadID: values[1], profile: profile) }
                    return ThreadIdentity(title: values[0], url: url)
                }
            }
        }
        return nil
    }

    static func desktopURL(environmentID: String, threadID: String, profile: String) -> URL? {
        guard UUID(uuidString: environmentID) != nil, !threadID.isEmpty else { return nil }
        let componentCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let thread = threadID.addingPercentEncoding(withAllowedCharacters: componentCharacters) else { return nil }
        let scheme = profile == "dev" ? "t3code-dev" : "t3code"
        // t3-thread links are handled inside T3's renderer; macOS uses the desktop protocol.
        return URL(string: "\(scheme)://threads/\(environmentID)/\(thread)")
    }

    private func row(path: String, sql: String, value: String) -> [String]? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var database: OpaquePointer?
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            if let database { sqlite3_close(database) }; return nil
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 30)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, 1, value, -1, transient) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return (0..<sqlite3_column_count(statement)).map { index in
            sqlite3_column_text(statement, index).map { String(cString: $0) } ?? ""
        }
    }

    static func selfTest() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("accessbar-thread-test-\(UUID().uuidString)")
        let profile = directory.appendingPathComponent(".t3/userdata")
        try! FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = UUID().uuidString
        try! environment.write(to: profile.appendingPathComponent("environment-id"), atomically: true, encoding: .utf8)
        var database: OpaquePointer?
        precondition(sqlite3_open(profile.appendingPathComponent("statev2.sqlite").path, &database) == SQLITE_OK)
        let schema = """
        CREATE TABLE orchestration_v2_projection_provider_threads (thread_id TEXT, payload_json TEXT);
        CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT, title TEXT);
        INSERT INTO orchestration_v2_projection_threads VALUES ('demo-thread', 'Example task');
        INSERT INTO orchestration_v2_projection_provider_threads VALUES ('demo-thread', '{"nativeThreadRef":{"nativeId":"native-test"}}');
        """
        precondition(sqlite3_exec(database, schema, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(database)
        let resolver = ThreadResolver(home: directory)
        precondition(resolver.resolve("native-test")?.title == "Example task")
        precondition(resolver.resolve("native-test")?.url?.absoluteString == "t3code://threads/\(environment)/demo-thread")
        precondition(desktopURL(environmentID: environment, threadID: "demo-thread", profile: "dev")?.scheme == "t3code-dev")
        let escaped = desktopURL(environmentID: environment, threadID: "thread:child/with?query#fragment%", profile: "userdata")!
        let components = URLComponents(url: escaped, resolvingAgainstBaseURL: false)!
        precondition(components.percentEncodedPath == "/\(environment)/thread%3Achild%2Fwith%3Fquery%23fragment%25")
        precondition(components.query == nil && components.fragment == nil)
        precondition(desktopURL(environmentID: "invalid", threadID: "demo-thread", profile: "userdata") == nil)
        precondition(desktopURL(environmentID: environment, threadID: "", profile: "userdata") == nil)
        precondition(resolver.resolve("unknown") == nil)
        precondition(resolver.resolve("' OR 1=1 --") == nil)
        precondition(resolver.resolve("") == nil)
        print("PASS: read-only thread attribution, desktop protocol, escaped thread IDs, absent metadata and bound SQL parameters")
    }
}
