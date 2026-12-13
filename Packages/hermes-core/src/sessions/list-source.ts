import type { DashboardAPI } from '../dashboard-api.ts'
import type { SessionSummary } from '../bots.ts'

/** One page of a profile's session list. */
export interface SessionListPage {
  sessions: SessionSummary[]
  /** Rows the server counts for the profile, past this page too. */
  total?: number
}

/** Where a profile's session list is read (HermesKit's `SessionListSource`). */
export interface SessionListSource {
  sessionsPage(profile: string, limit: number, offset: number): Promise<SessionListPage>
}

/**
 * Rows per page. The route caps `limit` at 500 (`hermes_cli/web_routers/profiles.py:573-576`);
 * Desktop's per-profile `session.list` scans and pickers read 200
 * (`apps/desktop/src/plugins/hermes-bots/canonical-chat.ts:34`, `components/session-picker.tsx:33`).
 */
export const sessionListPageSize = 200

/**
 * `GET /api/profiles/sessions`, as Desktop's sidebar reads a profile's recents
 * (`apps/desktop/src/api/sessions.ts::listAllProfileSessions`, called from
 * `listSidebarSessionsLegacy`): chats with at least one message, archived ones left out,
 * most recently active first. The gateway's `session.list` no longer serves this list: it
 * refuses `limit` over 200 and lists only running sessions unless asked for stored ones
 * (`gateway/session_controls.py:674-690`).
 */
export function sessionListSource(api: DashboardAPI): SessionListSource {
  return {
    async sessionsPage(profile, limit, offset) {
      const answer = await api.send('GET', '/api/profiles/sessions', {
        query: [
          ['limit', String(limit)], ['offset', String(offset)], ['min_messages', '1'],
          ['archived', 'exclude'], ['order', 'recent'], ['profile', profile],
        ],
      })
      const page = (answer ?? {}) as { sessions?: unknown; total?: unknown }
      return {
        sessions: Array.isArray(page.sessions) ? page.sessions as SessionSummary[] : [],
        ...(typeof page.total === 'number' ? { total: page.total } : {}),
      }
    },
  }
}

/**
 * Every page of `profile`'s list, read by offset until the server's `total` is reached or a
 * page comes back short. Pinned chats past a page are appended to every page
 * (`profiles.py::_pinned_window`), so a row already read is kept once.
 */
export async function readSessionList(source: SessionListSource, profile: string): Promise<SessionSummary[]> {
  const rows: SessionSummary[] = []
  const seen = new Set<string>()
  for (let offset = 0; ; offset += sessionListPageSize) {
    const page = await source.sessionsPage(profile, sessionListPageSize, offset)
    for (const row of page.sessions) {
      if (seen.has(row.id)) continue
      seen.add(row.id)
      rows.push(row)
    }
    const end = offset + sessionListPageSize
    if (page.sessions.length < sessionListPageSize || (page.total !== undefined && end >= page.total)) return rows
  }
}
