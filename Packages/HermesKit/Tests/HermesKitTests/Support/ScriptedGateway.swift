import Foundation
import HermesProtocol
import Synchronization

@testable import HermesKit

/// How the scripted gateway answers one request.
enum Reply: Sendable {
    case result(JSONValue)
    case error(code: Int, message: String)
}

/// A scripted gateway whose answers the test can change while it runs.
/// Methods without a reply are left unanswered.
final class ScriptedGateway: Sendable {
    let log = FrameLog()
    let transport = FakeTransport()
    private let replies: Mutex<[String: @Sendable (JSONValue) -> Reply?]>
    /// The session list pages (`GET /api/profiles/sessions`), as `SessionListSource`.
    let lists = ScriptedSessionList()

    init(_ replies: [String: @Sendable (JSONValue) -> Reply?] = [:]) {
        self.replies = Mutex(replies)
    }

    func on(_ method: String, _ reply: @escaping @Sendable (JSONValue) -> Reply?) {
        replies.withLock { $0[method] = reply }
    }

    func on(_ method: String, result: JSONValue) {
        on(method) { _ in .result(result) }
    }

    func start(epoch: String = "epoch-1") {
        transport.sendReady(epoch: epoch)
        Task {
            while !self.transport.isClosed {
                guard let frame = await self.transport.readSent() else { break }
                self.log.append(frame)
                guard let method = frame["method"]?.stringValue, frame["id"] != nil else { continue }
                if method == "client.capabilities" {
                    self.transport.respond(to: frame, result: ["server_requests": ["approval", "clarify", "sudo", "secret"]])
                    continue
                }
                let handler = self.replies.withLock { $0[method] }
                switch handler?(frame["params"] ?? .null) {
                case .result(let value)?: self.transport.respond(to: frame, result: value)
                case .error(let code, let message)?: self.transport.respondError(to: frame, code: code, message: message)
                case nil: break
                }
            }
        }
    }

    func params(_ method: String) -> [JSONValue] { log.requests(method).map { $0["params"] ?? .null } }
}

// MARK: Hermes-shaped payloads

/// `session.create` result (`contracts/sessions.py:142-147`).
func createdPayload(sid: String, key: String) -> JSONValue {
    ["session_id": .string(sid), "stored_session_id": .string(key), "message_count": 0, "messages": [],
     "info": ["model": "test-model"]]
}

/// Resume payload as Hermes sends it: `session_key`, no `stored_session_id`
/// (`methods_session.py:908-911`).
func resumedPayload(sid: String, key: String, messages: JSONValue = [], running: Bool = false) -> JSONValue {
    ["session_id": .string(sid), "resumed": .string(key), "session_key": .string(key),
     "message_count": .number(Double(messages.arrayValue?.count ?? 0)), "messages": messages,
     "info": ["model": "test-model"], "running": .bool(running), "status": "idle", "inflight": nil]
}

/// A plain `session.list` row (`methods_session.py:118-126,575`).
func sessionRow(id: String, title: String = "") -> JSONValue {
    ["id": .string(id), "title": .string(title), "preview": "", "started_at": 1_700_000_000,
     "message_count": 2, "source": "desktop"]
}

@MainActor
func makeTestConnection() -> GatewayConnection {
    var configuration = GatewayClient.Configuration()
    configuration.heartbeatInterval = nil
    return GatewayConnection(configuration: configuration, backoff: { _ in .milliseconds(1) })
}

extension ScriptedGateway {
    /// Default answers for a connect (empty lists and roster) where the test set none.
    func withDefaults() -> ScriptedGateway {
        let defaults: [String: JSONValue] = [
            "session.list": ["sessions": []],
            "profiles.list": ["profiles": [], "bot_mode_protocol": true, "install_id": "test"],
            "prompt.submit": ["status": "streaming"],
            // An empty catalog (`methods_tools.py:503-537`): `runSlash` loads one before gateway commands.
            "commands.catalog": ["pairs": [], "sub": [:], "canon": [:], "commands": [:], "categories": [],
                                 "skills": [:], "skill_count": 0, "warning": ""],
        ]
        replies.withLock { replies in
            for (method, result) in defaults where replies[method] == nil { replies[method] = { _ in .result(result) } }
        }
        return self
    }

    @MainActor
    func connect(cron: (any CronSource)? = nil, dashboard: (any DashboardAPI)? = nil,
                 search: (any SessionSearchSource)? = nil) async throws -> GatewayConnection {
        start()
        let connection = makeTestConnection()
        try await connection.connect(using: FakeConnector([transport], cron: cron, dashboard: dashboard,
                                                          search: search, list: lists))
        return connection
    }
}

/// Holds connections for the length of a test (sessions only reference theirs weakly).
@MainActor
final class ConnectionKeeper {
    private var connections: [GatewayConnection] = []

    nonisolated init() {}

    func keep(_ connection: GatewayConnection) { connections.append(connection) }
}

/// A profile's session list as the dashboard pages it (`GET /api/profiles/sessions`,
/// `hermes_cli/web_routers/profiles.py:570-668`): `rows` answers each profile's whole list,
/// paged here by `limit`/`offset`, with `total`. A profile in `held` waits until released.
final class ScriptedSessionList: SessionListSource, @unchecked Sendable {
    struct Call: Sendable, Equatable {
        var profile: String
        var limit: Int
        var offset: Int
    }

    private struct State {
        var rows: @Sendable (String) throws -> [JSONValue] = { _ in [] }
        var calls: [Call] = []
        var held: Set<String> = []
        var waiting: [(String, CheckedContinuation<Void, Never>)] = []
    }

    private let state = Mutex(State())

    /// Each profile's whole list; throwing refuses the read.
    func serve(_ rows: @escaping @Sendable (String) throws -> [JSONValue]) {
        state.withLock { $0.rows = rows }
    }

    func serve(_ rows: [JSONValue]) { serve { _ in rows } }

    var calls: [Call] { state.withLock { $0.calls } }
    func calls(for profile: String) -> [Call] { calls.filter { $0.profile == profile } }

    /// Reads of `profile` wait until `release(profile)`.
    func hold(_ profile: String) { _ = state.withLock { $0.held.insert(profile) } }

    func release(_ profile: String) {
        let ready = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.held.remove(profile)
            let ready = state.waiting.filter { $0.0 == profile }.map(\.1)
            state.waiting.removeAll { $0.0 == profile }
            return ready
        }
        for continuation in ready { continuation.resume() }
    }

    func sessionsPage(profile: String, limit: Int, offset: Int) async throws -> SessionListPage {
        let held = state.withLock { state -> Bool in
            state.calls.append(Call(profile: profile, limit: limit, offset: offset))
            return state.held.contains(profile)
        }
        if held {
            await withCheckedContinuation { continuation in
                let stillHeld = state.withLock { state -> Bool in
                    guard state.held.contains(profile) else { return false }
                    state.waiting.append((profile, continuation))
                    return true
                }
                if !stillHeld { continuation.resume() }
            }
        }
        let all = try state.withLock { $0.rows }(profile)
        let page = Array(all.dropFirst(offset).prefix(limit))
        let data = try JSONEncoder().encode(JSONValue.array(page))
        return SessionListPage(sessions: try JSONDecoder().decode([SessionSummary].self, from: data), total: all.count)
    }
}

/// A refused list read.
struct ScriptedListError: Error, CustomStringConvertible {
    var description: String { "unavailable" }
}
