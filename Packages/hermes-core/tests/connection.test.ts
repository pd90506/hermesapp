import { afterEach, describe, expect, test, vi } from 'vitest'
import { DashboardError, GatewayConnection, exponentialBackoff, type GatewayConnector, type MessageTransport, type SessionSummary } from '../src/index.ts'
import bots from '../../fixtures/bots.json' with { type: 'json' }
import { FakeTransport, answering } from './fake-transport.ts'

afterEach(() => vi.useRealTimers())

function row(id: string, source = 'desktop') {
  return { id, title: id, preview: '', started_at: 1, message_count: 1, source }
}

/** A connector whose sockets answer profiles.list, and whose session lists come in pages. */
function server(sessionsFor: (params: { profile: string }) => unknown[], total?: (profile: string) => number) {
  const sockets: FakeTransport[] = []
  const listCalls: Array<{ limit: number; offset: number; profile: string }> = []
  let failNext: Error | undefined
  const connector: GatewayConnector = {
    sessionListSource: {
      async sessionsPage(profile, limit, offset) {
        listCalls.push({ limit, offset, profile })
        const all = sessionsFor({ profile }) as SessionSummary[]
        return { sessions: all.slice(offset, offset + limit), ...(total ? { total: total(profile) } : {}) }
      },
    },
    async makeTransport(): Promise<MessageTransport> {
      if (failNext) { const error = failNext; failNext = undefined; throw error }
      const socket = new FakeTransport()
      socket.respond = answering({ 'profiles.list': { profiles: bots.profiles } })
      const connect = socket.connect.bind(socket)
      socket.connect = async () => {
        await connect()
        queueMicrotask(() => socket.ready())
      }
      sockets.push(socket)
      return socket
    },
  }
  return { connector, sockets, listCalls, failWith: (error: Error) => { failNext = error } }
}

describe('GatewayConnection', () => {
  test('connects, lists the bots and the default profile\'s sessions', async () => {
    const fake = server(() => [row('a'), row('cron-run', 'cron'), row('b', 'tui')])
    const connection = new GatewayConnection()
    await connection.connect(fake.connector)
    await connection.settled()
    const snapshot = connection.get()
    expect(snapshot.link).toEqual({ phase: 'connected' })
    expect(snapshot.bots.map((bot) => bot.name)).toEqual(['default', 'writer', 'research_team--b', 'ops'])
    expect(snapshot.selectedProfile).toBe('default')
    expect(snapshot.sessions.default?.map((s) => s.id)).toEqual(['a', 'b'])
    // One short page is the whole list.
    expect(fake.listCalls).toEqual([{ limit: 200, offset: 0, profile: 'default' }])
  })

  test('a long list is read page by page until the total', async () => {
    const fake = server(() => Array.from({ length: 450 }, (_, i) => row(`s${i}`)), () => 450)
    const connection = new GatewayConnection()
    await connection.connect(fake.connector)
    await connection.settled()
    expect(fake.listCalls.map((c) => [c.limit, c.offset])).toEqual([[200, 0], [200, 200], [200, 400]])
    expect(connection.get().sessions.default).toHaveLength(450)
  })

  test('a list of exactly a page stops at the total, and a pinned row repeated on the next page is kept once', async () => {
    const rows = Array.from({ length: 200 }, (_, i) => row(`s${i}`))
    const fake = server(() => rows, () => 200)
    const connection = new GatewayConnection()
    await connection.connect(fake.connector)
    await connection.settled()
    expect(fake.listCalls).toHaveLength(1)

    const pinned = row('pinned')
    const paged: GatewayConnector = {
      ...fake.connector,
      sessionListSource: {
        async sessionsPage(_profile, _limit, offset) {
          return { sessions: offset === 0 ? [...rows, pinned] : [pinned] }
        },
      },
    }
    const again = new GatewayConnection()
    await again.connect(paged)
    await again.settled()
    expect(again.get().sessions.default?.filter((s) => s.id === 'pinned')).toHaveLength(1)
    expect(again.get().sessions.default).toHaveLength(201)
  })

  test('selecting a profile reads its sessions', async () => {
    const fake = server(({ profile }) => [row(`${profile}-1`)])
    const connection = new GatewayConnection()
    await connection.connect(fake.connector)
    await connection.settled()
    connection.selectProfile('writer')
    await vi.waitFor(() => expect(connection.get().sessions.writer?.map((s) => s.id)).toEqual(['writer-1']))
    expect(connection.get().selectedProfile).toBe('writer')
  })

  test('sessions.changed refreshes the lists', async () => {
    let n = 0
    const fake = server(() => [row(`v${n}`)])
    const connection = new GatewayConnection()
    await connection.connect(fake.connector)
    await connection.settled()
    n = 1
    fake.sockets[0]!.push({ jsonrpc: '2.0', method: 'event', params: { type: 'sessions.changed' } })
    await vi.waitFor(() => expect(connection.get().sessions.default?.[0]?.id).toBe('v1'))
  })

  test('a dropped socket reconnects with a new transport', async () => {
    const fake = server(() => [row('a')])
    const connection = new GatewayConnection({ backoff: () => 5 })
    await connection.connect(fake.connector)
    await connection.settled()
    fake.sockets[0]!.drop()
    expect(connection.get().link).toEqual({ phase: 'reconnecting', attempt: 1 })
    await vi.waitFor(() => expect(connection.get().link).toEqual({ phase: 'connected' }))
    expect(fake.sockets).toHaveLength(2)
  })

  test('a rejected sign-in stops reconnecting', async () => {
    const fake = server(() => [])
    const connection = new GatewayConnection({ backoff: () => 5 })
    await connection.connect(fake.connector)
    fake.failWith(new DashboardError('invalidCredentials', 401))
    fake.sockets[0]!.drop()
    await vi.waitFor(() => expect(connection.get().link).toEqual({ phase: 'failed', message: 'Username or password was rejected.' }))
  })

  test('a failed first connect reports it', async () => {
    const fake = server(() => [])
    fake.failWith(new DashboardError('http', 502))
    const connection = new GatewayConnection()
    await expect(connection.connect(fake.connector)).rejects.toBeInstanceOf(DashboardError)
    expect(connection.get().link).toEqual({ phase: 'failed', message: 'The dashboard answered HTTP 502.' })
  })

  test('shows trying only after the notice delay', async () => {
    vi.useFakeTimers()
    const connection = new GatewayConnection({ tryingNoticeDelayMs: 5000 })
    const never: GatewayConnector = { makeTransport: () => new Promise(() => {}) }
    void connection.connect(never)
    await vi.advanceTimersByTimeAsync(4999)
    expect(connection.get().isTryingNoticeably).toBe(false)
    await vi.advanceTimersByTimeAsync(2)
    expect(connection.get().isTryingNoticeably).toBe(true)
  })

  test('disconnect forgets everything', async () => {
    const fake = server(() => [row('a')])
    const connection = new GatewayConnection()
    await connection.connect(fake.connector)
    await connection.settled()
    await connection.disconnect()
    expect(connection.get()).toMatchObject({ link: { phase: 'disconnected' }, bots: [], sessions: {} })
    expect(fake.sockets[0]!.closed).toBe(true)
  })
})

test('backoff: 0.5 s doubling to 30 s, with 20 % jitter', () => {
  expect(exponentialBackoff(1, () => 0.5)).toBe(500)
  expect(exponentialBackoff(3, () => 0.5)).toBe(2000)
  expect(exponentialBackoff(20, () => 0.5)).toBe(30000)
  expect(exponentialBackoff(1, () => 0)).toBe(400)
  expect(exponentialBackoff(1, () => 1)).toBe(600)
})
