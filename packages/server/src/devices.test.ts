import { afterEach, describe, expect, it } from 'vitest'
import { loadConfig } from './config.js'
import { openDatabase } from './db/index.js'
import { DeviceStore } from './devices.js'
import { createLogger } from './logger.js'
import { buildServer } from './server.js'
import { FakeSonosDriver } from './sonos/fake-driver.js'

const PASSWORD = { SLIPMAT_PASSWORD: 'hunter2', SLIPMAT_SESSION_SECRET: 'x'.repeat(32) }

describe('paired devices', () => {
  const servers: Awaited<ReturnType<typeof buildServer>>[] = []

  // In-memory database and the fake household: nothing here reaches a speaker.
  const build = async (env: Record<string, string> = {}) => {
    const app = await buildServer({
      config: loadConfig({
        SLIPMAT_LOG_LEVEL: 'error',
        SLIPMAT_FAKE_SONOS: '1',
        SLIPMAT_DATA_DIR: ':memory:',
        ...env,
      }),
      logger: createLogger({ logLevel: 'error' }),
      driver: new FakeSonosDriver(),
    })
    servers.push(app)
    return app
  }

  afterEach(async () => {
    await Promise.all(servers.splice(0).map((app) => app.close()))
  })

  const pair = (app: Awaited<ReturnType<typeof build>>, payload: Record<string, unknown>) =>
    app.inject({ method: 'POST', url: '/api/devices/pair', payload })

  const bearer = (token: string) => ({ authorization: `Bearer ${token}` })

  it('pairs straight away when there is no password', async () => {
    const app = await build()
    const res = await pair(app, { name: 'Alex’s iPhone' })
    expect(res.statusCode).toBe(200)
    const { deviceId, token } = res.json()
    expect(deviceId).toEqual(expect.any(String))
    expect(token).toMatch(/^[A-Za-z0-9_-]{40,}$/)

    const list = await app.inject({ method: 'GET', url: '/api/devices' })
    expect(list.json().devices).toEqual([
      { id: deviceId, name: 'Alex’s iPhone', createdAt: expect.any(String), lastSeenAt: null },
    ])
  })

  it('needs the password to pair when one is set', async () => {
    const app = await build(PASSWORD)
    expect((await pair(app, { name: 'Phone' })).statusCode).toBe(401)
    expect((await pair(app, { name: 'Phone', password: 'wrong' })).statusCode).toBe(401)

    const res = await pair(app, { name: 'Phone', password: 'hunter2' })
    expect(res.statusCode).toBe(200)
    expect(res.json().token).toEqual(expect.any(String))
  })

  it('accepts the token wherever a session cookie would do', async () => {
    const app = await build(PASSWORD)
    const { token } = (await pair(app, { name: 'Phone', password: 'hunter2' })).json()

    expect((await app.inject({ method: 'GET', url: '/api/system' })).statusCode).toBe(401)
    const authed = await app.inject({ method: 'GET', url: '/api/system', headers: bearer(token) })
    expect(authed.statusCode).toBe(200)
    const write = await app.inject({
      method: 'PUT',
      url: '/api/blocklist',
      headers: bearer(token),
      payload: { rules: [] },
    })
    expect(write.statusCode).toBe(200)

    const devices = await app.inject({ method: 'GET', url: '/api/devices', headers: bearer(token) })
    expect(devices.json().devices[0].lastSeenAt).toEqual(expect.any(String))
  })

  it('still checks the Host header for a device', async () => {
    const app = await build(PASSWORD)
    const { token } = (await pair(app, { name: 'Phone', password: 'hunter2' })).json()
    const res = await app.inject({
      method: 'GET',
      url: '/api/system',
      headers: { ...bearer(token), host: 'evil.example.com' },
    })
    expect(res.statusCode).toBe(421)
  })

  it('refuses a revoked token, even with auth off', async () => {
    const app = await build()
    const { deviceId, token } = (await pair(app, { name: 'Phone' })).json()
    const ok = await app.inject({ method: 'GET', url: '/api/system', headers: bearer(token) })
    expect(ok.statusCode).toBe(200)

    const revoke = await app.inject({ method: 'DELETE', url: `/api/devices/${deviceId}` })
    expect(revoke.statusCode).toBe(204)
    expect((await app.inject({ method: 'GET', url: '/api/devices' })).json().devices).toEqual([])

    // Told it is no longer paired, rather than carrying on as if it were.
    const after = await app.inject({ method: 'GET', url: '/api/system', headers: bearer(token) })
    expect(after.statusCode).toBe(401)
  })

  it('makes a pairing guesser wait, sharing the login throttle', async () => {
    const app = await build(PASSWORD)
    for (let i = 0; i < 5; i++) {
      await app.inject({ method: 'POST', url: '/api/auth/login', payload: { password: 'no' } })
      await pair(app, { name: 'Phone', password: 'no' })
    }
    const locked = await pair(app, { name: 'Phone', password: 'hunter2' })
    expect(locked.statusCode).toBe(429)
    expect(Number(locked.headers['retry-after'])).toBeGreaterThan(0)
  })
})

describe('DeviceStore', () => {
  it('keeps only a hash of the token', () => {
    const db = openDatabase({ inMemory: true })
    const store = new DeviceStore(db)
    const { token } = store.pair('Phone')
    const raw = JSON.stringify(db.$client.prepare('SELECT * FROM devices').all())
    expect(raw).not.toContain(token)
    expect(store.authenticate(token)?.name).toBe('Phone')
    expect(store.authenticate(`${token}x`)).toBeUndefined()
  })

  it('notes when a device was last seen at most once a minute', () => {
    let now = Date.parse('2026-01-01T10:00:00.000Z')
    const store = new DeviceStore(openDatabase({ inMemory: true }), () => now)
    const { token } = store.pair('Phone')

    expect(store.authenticate(token)?.lastSeenAt).toBe('2026-01-01T10:00:00.000Z')
    now += 30_000
    expect(store.authenticate(token)?.lastSeenAt).toBe('2026-01-01T10:00:00.000Z')
    now += 30_000
    expect(store.authenticate(token)?.lastSeenAt).toBe('2026-01-01T10:01:00.000Z')
  })
})
