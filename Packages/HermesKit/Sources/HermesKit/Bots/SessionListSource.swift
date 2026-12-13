import Foundation
import HermesProtocol

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One page of a profile's session list.
public struct SessionListPage: Sendable, Decodable {
    public var sessions: [SessionSummary]
    /// Rows the server counts for the profile, past this page too.
    public var total: Int?

    public init(sessions: [SessionSummary], total: Int? = nil) {
        self.sessions = sessions
        self.total = total
    }
}

/// Where a profile's session list is read.
public protocol SessionListSource: Sendable {
    func sessionsPage(profile: String, limit: Int, offset: Int) async throws -> SessionListPage
}

public enum SessionListReader {
    /// Rows per page. The route caps `limit` at 500 (`hermes_cli/web_routers/profiles.py:573-576`);
    /// Desktop's per-profile `session.list` scans and pickers read 200
    /// (`apps/desktop/src/plugins/hermes-bots/canonical-chat.ts:34`, `components/session-picker.tsx:33`).
    public static let pageSize = 200

    /// Every page of `profile`'s list, read by offset until the server's `total` is reached or
    /// a page comes back short. Pinned chats past a page are appended to every page
    /// (`profiles.py::_pinned_window`), so a row already read is kept once.
    public static func read(_ source: any SessionListSource, profile: String) async throws -> [SessionSummary] {
        var rows: [SessionSummary] = []
        var seen: Set<String> = []
        var offset = 0
        while true {
            let page = try await source.sessionsPage(profile: profile, limit: pageSize, offset: offset)
            for row in page.sessions where seen.insert(row.id).inserted { rows.append(row) }
            let end = offset + pageSize
            if page.sessions.count < pageSize || (page.total.map { end >= $0 } ?? false) { return rows }
            offset = end
        }
    }
}

extension DashboardClient {
    /// `GET /api/profiles/sessions`, as Desktop's sidebar reads a profile's recents
    /// (`apps/desktop/src/api/sessions.ts::listAllProfileSessions`, called from
    /// `listSidebarSessionsLegacy`): chats with at least one message, archived ones left out,
    /// most recently active first. The gateway's `session.list` no longer serves this list: it
    /// refuses `limit` over 200 and lists only running sessions unless asked for stored ones
    /// (`gateway/session_controls.py:674-690`).
    public func profileSessionsPage(profile: String, limit: Int, offset: Int, bearer: String? = nil) async throws -> SessionListPage {
        var request = request(path: "/api/profiles/sessions", method: "GET", query: [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "min_messages", value: "1"),
            URLQueryItem(name: "archived", value: "exclude"),
            URLQueryItem(name: "order", value: "recent"),
            URLQueryItem(name: "profile", value: profile),
        ])
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        return try await send(request)
    }
}

extension DashboardConnector: SessionListSource {
    public func sessionsPage(profile: String, limit: Int, offset: Int) async throws -> SessionListPage {
        try await authorized { try await dashboard.profileSessionsPage(profile: profile, limit: limit, offset: offset, bearer: $0) }
    }
}
