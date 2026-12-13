import Foundation
import HermesProtocol
import Testing
@testable import HermesKit

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SessionNavigationTests {
    private func connect() async throws -> (GatewayConnection, ScriptedGateway) {
        let gateway = ScriptedGateway().withDefaults()
        gateway.on("profiles.list", result: [
            "profiles": [profileRowPayload("coder"), profileRowPayload("default", isDefault: true)],
            "bot_mode_protocol": true, "install_id": "test",
        ])
        gateway.on("session.create", result: createdPayload(sid: "new", key: "new-key"))
        gateway.on("session.resume") { params in
            .result(resumedPayload(sid: "runtime", key: params["session_id"]?.stringValue ?? ""))
        }
        let connection = try await gateway.connect()
        #expect(await eventually { connection.listsRefreshTask == nil })
        return (connection, gateway)
    }

    @Test func navigationDoesNotOpenOrCreateChats() async throws {
        let (connection, gateway) = try await connect()
        #expect(connection.listProfile == "default")
        let active = try await connection.newSideChat(profile: "default")
        #expect(await eventually { connection.listsRefreshTask == nil })
        let composer = connection.composer(for: active)
        composer.draft = "Keep this draft"
        let creates = gateway.params("session.create").count
        connection.navigationPage = .sessions
        connection.selectListProfile("coder")
        await connection.refreshSessionList()
        connection.navigationPage = .bots
        #expect(connection.activeSession === active)
        #expect(connection.composer(for: active) === composer)
        #expect(composer.draft == "Keep this draft")
        #expect(gateway.params("session.create").count == creates)
        #expect(gateway.params("session.resume").isEmpty)
        #expect(gateway.params("prompt.submit").isEmpty)
        #expect(gateway.params("session.interrupt").isEmpty)
    }

    @Test func readsEveryPageOfTheProfilesList() async throws {
        let (connection, gateway) = try await connect()
        let rows = (0..<450).map { sessionRow(id: "s\($0)") } + [sessionRow(id: "bot", title: "Bot Chat")]
        gateway.lists.serve { $0 == "coder" ? rows : [] }
        connection.navigationPage = .sessions
        connection.selectListProfile("coder")
        await connection.refreshSessionList()
        #expect(connection.history.count == 450)
        #expect(connection.history.allSatisfy { $0.profile == "coder" })
        // Pages of 200 by offset, up to the server's total of 451.
        #expect(gateway.lists.calls(for: "coder").map { [$0.limit, $0.offset] } == [[200, 0], [200, 200], [200, 400]])
        let entry = try #require(connection.history.last)
        let session = try await connection.open(entry)
        #expect(session.profile == "coder")
        #expect(gateway.params("session.resume").last?["session_id"] == "s449")
        #expect(gateway.params("session.resume").last?["profile"] == "coder")
    }

    /// A pinned chat past a page comes back on every page (`profiles.py::_pinned_window`): it is listed once.
    @Test func aPinnedRowRepeatedOnTheNextPageIsListedOnce() async throws {
        let rows = (0..<200).map { sessionRow(id: "s\($0)") }
        let pinned = sessionRow(id: "pinned")
        let source = PinnedPages(rows: rows, pinned: pinned)
        let gateway = ScriptedGateway().withDefaults()
        gateway.on("profiles.list", result: [
            "profiles": [profileRowPayload("default", isDefault: true)], "bot_mode_protocol": true, "install_id": "test",
        ])
        gateway.start()
        let other = makeTestConnection()
        try await other.connect(using: FakeConnector([gateway.transport], list: source))
        #expect(await eventually { other.listsRefreshTask == nil && other.listProfile == "default" })
        await other.refreshSessionList()
        #expect(other.history.count == 201)
        #expect(other.history.filter { $0.summary.id == "pinned" }.count == 1)
    }

    @Test func lateProfileResultCannotReplaceNewProfileAndErrorsRetry() async throws {
        let (connection, gateway) = try await connect()
        gateway.lists.serve { $0 == "coder" ? [] : [sessionRow(id: "default-session")] }
        gateway.lists.hold("coder")
        connection.selectListProfile("coder")
        let old = Task { await connection.refreshSessionList() }
        #expect(await eventually { !gateway.lists.calls(for: "coder").isEmpty })
        connection.selectListProfile("default")
        await connection.refreshSessionList()
        gateway.lists.serve { $0 == "coder" ? [sessionRow(id: "stale")] : [sessionRow(id: "default-session")] }
        gateway.lists.release("coder")
        await old.value
        #expect(connection.history.map(\.summary.id) == ["default-session"])
        #expect(!connection.sessionListLoading)
        gateway.lists.serve { _ in throw ScriptedListError() }
        await connection.refreshSessionList()
        #expect(connection.sessionListError != nil)
        #expect(connection.history.map(\.summary.id) == ["default-session"])
        gateway.lists.serve([])
        await connection.refreshSessionList()
        #expect(connection.sessionListError == nil)
        #expect(connection.history.isEmpty)
    }

    /// The sidebar's "New chat" row: enabled only while connected with a roster profile selected.
    @Test func newChatNeedsAConnectionAndARosterProfile() async throws {
        #expect(!GatewayConnection().canStartListChat)
        let (connection, _) = try await connect()
        #expect(connection.listProfileBot?.name == "default")
        #expect(connection.canStartListChat)
        connection.selectListProfile("coder")
        #expect(connection.listProfileBot?.name == "coder")
        #expect(connection.canStartListChat)
        connection.selectListProfile("ghost")  // not in the roster
        #expect(connection.listProfileBot == nil)
        #expect(!connection.canStartListChat)
        connection.selectListProfile(nil)
        #expect(!connection.canStartListChat)
        connection.selectListProfile("coder")
        // A failed reconnect keeps the roster and the selection, but not the connection.
        await #expect(throws: (any Error).self) { try await connection.connect(using: FakeConnector([])) }
        #expect(connection.listProfileBot?.name == "coder")
        #expect(!connection.canStartListChat)
        await connection.disconnect()
        #expect(connection.listProfileBot == nil)
        #expect(!connection.canStartListChat)
    }

    @Test func aReconnectDoesNotLeaveTheListLoading() async throws {
        let (connection, gateway) = try await connect()
        gateway.lists.hold("coder")
        connection.selectListProfile("coder")
        let read = Task { await connection.refreshSessionList() }
        #expect(await eventually { !gateway.lists.calls(for: "coder").isEmpty })
        #expect(connection.sessionListLoading)
        // A reconnect attempt that fails: a new generation, no client, no new read.
        await #expect(throws: (any Error).self) { try await connection.connect(using: FakeConnector([])) }
        gateway.lists.release("coder")
        await read.value
        #expect(!connection.sessionListLoading)
        #expect(connection.history.isEmpty)
    }

    /// `historyProfile` says when `history` is the selected profile's list, so an empty
    /// one reads as "no sessions" only after the read (`ProfileChats.restore`).
    @Test func historyProfileMarksTheListAsRead() async throws {
        let (connection, gateway) = try await connect()
        gateway.lists.hold("coder")
        connection.selectListProfile("coder")
        #expect(connection.historyProfile == nil)
        let old = Task { await connection.refreshSessionList() }
        #expect(await eventually { !gateway.lists.calls(for: "coder").isEmpty })
        #expect(connection.historyProfile == nil)
        connection.selectListProfile("default")
        await connection.refreshSessionList()
        #expect(connection.historyProfile == "default")
        #expect(connection.history.isEmpty)
        let reads = connection.sessionListReads
        await connection.refreshSessionList()
        #expect(connection.sessionListReads == reads + 1)
        // A late answer for the profile left behind marks nothing.
        connection.selectListProfile("coder")
        gateway.lists.serve { $0 == "coder" ? [sessionRow(id: "stale")] : [] }
        gateway.lists.release("coder")
        await old.value
        #expect(connection.historyProfile == nil)
    }

    /// A profile picked again shows the list it had, at once, while it is read again
    /// (the user, 2026-11-12: every switch showed "Loading sessions…").
    @Test func aProfilePickedAgainShowsItsListAtOnce() async throws {
        let (connection, gateway) = try await connect()
        gateway.lists.serve { [sessionRow(id: $0 == "coder" ? "c1" : "d1")] }
        connection.selectListProfile("coder")
        await connection.refreshSessionList()
        #expect(connection.history.map(\.id) == ["coder/c1"])
        connection.selectListProfile("default")
        #expect(connection.history.isEmpty && connection.historyProfile == nil)
        await connection.refreshSessionList()
        #expect(connection.history.map(\.id) == ["default/d1"])

        // Back on coder: its rows before any read, and a read replaces them.
        gateway.lists.hold("coder")
        connection.selectListProfile("coder")
        #expect(connection.history.map(\.id) == ["coder/c1"])
        #expect(connection.historyProfile == "coder")
        let reads = connection.sessionListReads
        let sent = gateway.lists.calls(for: "coder").count
        let read = Task { await connection.refreshSessionList() }
        #expect(await eventually { gateway.lists.calls(for: "coder").count > sent })
        #expect(connection.sessionListLoading)
        #expect(connection.history.map(\.id) == ["coder/c1"])
        gateway.lists.serve { $0 == "coder" ? [sessionRow(id: "c2"), sessionRow(id: "c1")] : [sessionRow(id: "d1")] }
        gateway.lists.release("coder")
        await read.value
        #expect(connection.history.map(\.id) == ["coder/c2", "coder/c1"])
        #expect(connection.sessionListReads == reads + 1)
    }

    /// The lists kept from the last launch (`SessionListCache`) show before the connect:
    /// the roster, the picked profile's sessions and what their rows read. The first
    /// read after the connect replaces them, in one request.
    @Test func keptListsShowBeforeTheConnect() async throws {
        let (first, gateway) = try await connect()
        gateway.lists.serve([sessionRow(id: "c1", title: "Kept")])
        first.selectListProfile("coder")
        await first.refreshSessionList()
        await first.rowActivityTask?.value
        let kept = try JSONDecoder().decode(SessionListCache.self, from: JSONEncoder().encode(first.listCache))
        #expect(kept == first.listCache)
        #expect(kept.profiles.map(\.name) == ["default", "coder"])
        #expect(kept.lists["coder"]?.rows.map(\.id) == ["c1"])

        let next = GatewayConnection()
        var changes = 0
        next.listCacheChanged = { changes += 1 }
        next.preferredListProfile = "coder"
        next.restore(kept)
        #expect(next.state == .disconnected)
        #expect(next.bots.map(\.name) == ["default", "coder"])
        #expect(next.listProfile == "coder")
        #expect(next.history.map(\.summary.title) == ["Kept"])
        #expect(next.historyProfile == "coder" && next.sessionListReads == 0)
        #expect(next.listCache == kept)

        let server = ScriptedGateway().withDefaults()
        server.on("profiles.list", result: [
            "profiles": [profileRowPayload("coder"), profileRowPayload("default", isDefault: true)],
            "bot_mode_protocol": true, "install_id": "test",
        ])
        server.lists.serve([sessionRow(id: "c2", title: "New")])
        next.navigationPage = .sessions
        server.start()
        try await next.connect(using: FakeConnector([server.transport], list: server.lists))
        #expect(await eventually { next.history.map(\.summary.title) == ["New"] })
        #expect(next.listProfile == "coder")
        #expect(server.lists.calls(for: "coder").count == 1)
        #expect(changes > 0)
        // A disconnect forgets them, and says so, so the app's copy goes too.
        await next.disconnect()
        #expect(next.listCache.isEmpty)
    }
}

/// One page of `rows` with `pinned` appended, then a page of `pinned` alone, as the route
/// back-fills a pinned chat past the window (`hermes_cli/web_routers/profiles.py::_pinned_window`).
private struct PinnedPages: SessionListSource {
    var rows: [JSONValue]
    var pinned: JSONValue

    func sessionsPage(profile: String, limit: Int, offset: Int) async throws -> SessionListPage {
        let page: [JSONValue] = offset == 0 ? rows + [pinned] : [pinned]
        let data = try JSONEncoder().encode(JSONValue.array(page))
        return SessionListPage(sessions: try JSONDecoder().decode([SessionSummary].self, from: data))
    }
}
