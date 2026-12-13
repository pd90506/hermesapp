import { describe, expect, test } from 'vitest'
import { sessionListSource, type DashboardAPI, type DashboardCallOptions } from '../../src/index.ts'

describe('sessionListSource', () => {
  test('reads a profile page as Desktop\'s sidebar does', async () => {
    const calls: Array<{ method: string; path: string; options?: DashboardCallOptions }> = []
    const api: DashboardAPI = {
      async send(method, path, options) {
        calls.push({ method, path, ...(options ? { options } : {}) })
        return { sessions: [{ id: 'a', title: 'A', source: 'desktop', message_count: 2 }], total: 7, limit: 200, offset: 200 }
      },
    }
    const page = await sessionListSource(api).sessionsPage('writer', 200, 200)
    expect(calls).toEqual([{
      method: 'GET', path: '/api/profiles/sessions', options: {
        query: [['limit', '200'], ['offset', '200'], ['min_messages', '1'], ['archived', 'exclude'], ['order', 'recent'], ['profile', 'writer']],
      },
    }])
    expect(page).toEqual({ sessions: [{ id: 'a', title: 'A', source: 'desktop', message_count: 2 }], total: 7 })
  })
})
