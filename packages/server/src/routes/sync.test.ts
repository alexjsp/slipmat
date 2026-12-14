import { syncResponseSchema } from '@slipmat/shared'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { loadConfig } from '../config.js'
import { createLogger } from '../logger.js'
import { buildServer } from '../server.js'
import { FakeSonosDriver } from '../sonos/fake-driver.js'

const KITCHEN = 'RINCON_KITCHEN01400'
const BEDROOM = 'RINCON_BEDROOM01400'

const webPreset = {
  name: 'Morning',
  zones: [
    { zoneId: KITCHEN, volume: 30, isCoordinator: true },
    { zoneId: BEDROOM, volume: 12 },
  ],
  sources: [{ kind: 'raw_uri', ref: 'x-sonos-http:song:1.mp4', label: 'A track' }],
}

const thursdays = {
  label: 'Thursdays',
  enabled: true,
  condition: { daysOfWeek: [4] },
  effect: { volumeDelta: 5 },
}

/** What a device pushes: the editor's input plus rules, position and its own timestamp. */
const pushed = (updatedAt: string, overrides: Record<string, unknown> = {}) => ({
  ...webPreset,
  name: 'From the phone',
  rules: [thursdays],
  position: 3,
  updatedAt,
  ...overrides,
})

// Driver is injected and the database is in-memory, so nothing here reaches a
// real household or leaves state behind.
describe('sync routes', () => {
  let app: Awaited<ReturnType<typeof buildServer>>

  beforeEach(async () => {
    app = await buildServer({
      config: loadConfig({
        SLIPMAT_LOG_LEVEL: 'error',
        SLIPMAT_FAKE_SONOS: '1',
        SLIPMAT_DATA_DIR: ':memory:',
      }),
      logger: createLogger({ logLevel: 'error' }),
      driver: new FakeSonosDriver(),
    })
  })

  afterEach(async () => {
    await app.close()
  })

  const sync = async (since?: string) => {
    const res = await app.inject({
      method: 'GET',
      url: since === undefined ? '/api/sync' : `/api/sync?since=${since}`,
    })
    expect(res.statusCode).toBe(200)
    return syncResponseSchema.parse(res.json())
  }

  const createOnWeb = async () => {
    const res = await app.inject({ method: 'POST', url: '/api/presets', payload: webPreset })
    expect(res.statusCode).toBe(201)
    return res.json().preset
  }

  const push = (id: string, body: Record<string, unknown>) =>
    app.inject({ method: 'PUT', url: `/api/sync/presets/${id}`, payload: body })

  const remove = (id: string, deletedAt: string) =>
    app.inject({ method: 'DELETE', url: `/api/sync/presets/${id}?deletedAt=${deletedAt}` })

  describe('the change feed', () => {
    it('sends everything without a cursor, then nothing until something changes', async () => {
      const preset = await createOnWeb()

      const first = await sync()
      expect(first.full).toBe(true)
      expect(first.presets.map((p) => p.id)).toEqual([preset.id])
      expect(first.blocklist).toBeNull()

      const second = await sync(first.cursor)
      expect(second).toEqual({
        cursor: first.cursor,
        presets: [],
        deletedPresetIds: [],
        blocklist: null,
        full: false,
      })
    })

    it('carries a preset with its rules and without resolver metadata', async () => {
      await push('phone-1', pushed('2026-03-01T09:00:00.000Z'))
      const [preset] = (await sync()).presets

      expect(preset).toEqual({
        id: 'phone-1',
        name: 'From the phone',
        icon: null,
        color: null,
        zones: expect.arrayContaining([
          { zoneId: KITCHEN, zoneName: 'Kitchen', volume: 30, isCoordinator: true },
          { zoneId: BEDROOM, zoneName: 'Bedroom', volume: 12, isCoordinator: false },
        ]),
        sources: [
          {
            id: expect.any(String),
            kind: 'raw_uri',
            ref: 'x-sonos-http:song:1.mp4',
            label: 'A track',
            position: 0,
          },
        ],
        rules: [thursdays],
        shuffle: true,
        repeatAll: true,
        dedupe: true,
        pauseOthers: false,
        crossfade: false,
        shrink: null,
        homekitEnabled: false,
        partyMode: false,
        partyHideExplicit: false,
        webhookToken: expect.stringMatching(/^[A-Za-z0-9_-]{20,}$/),
        position: 3,
        createdAt: expect.any(String),
        updatedAt: '2026-03-01T09:00:00.000Z',
      })
    })

    it('moves for every kind of edit made in the web UI', async () => {
      const preset = await createOnWeb()
      let { cursor } = await sync()

      const expectChanged = async (check: (feed: Awaited<ReturnType<typeof sync>>) => void) => {
        const feed = await sync(cursor)
        expect(Number(feed.cursor)).toBeGreaterThan(Number(cursor))
        check(feed)
        cursor = feed.cursor
      }

      await app.inject({
        method: 'PATCH',
        url: `/api/presets/${preset.id}`,
        payload: { ...webPreset, name: 'Renamed' },
      })
      await expectChanged((feed) => expect(feed.presets.map((p) => p.name)).toEqual(['Renamed']))

      await app.inject({
        method: 'PUT',
        url: `/api/presets/${preset.id}/rules`,
        payload: { rules: [thursdays] },
      })
      await expectChanged((feed) => expect(feed.presets[0]?.rules).toEqual([thursdays]))

      const token = await app.inject({
        method: 'POST',
        url: `/api/presets/${preset.id}/regenerate-token`,
      })
      await expectChanged((feed) =>
        expect(feed.presets[0]?.webhookToken).toBe(token.json().webhookToken),
      )

      const rule = { field: 'artist', match: 'is', pattern: 'Nickelback', enabled: true }
      await app.inject({ method: 'PUT', url: '/api/blocklist', payload: { rules: [rule] } })
      await expectChanged((feed) => {
        expect(feed.presets).toEqual([])
        expect(feed.blocklist?.rules).toEqual([rule])
      })

      await app.inject({ method: 'DELETE', url: `/api/presets/${preset.id}` })
      await expectChanged((feed) => {
        expect(feed.presets).toEqual([])
        expect(feed.deletedPresetIds).toEqual([{ id: preset.id, deletedAt: expect.any(String) }])
      })
    })

    it('starts over when it does not recognise the cursor', async () => {
      await createOnWeb()
      const { cursor } = await sync()
      for (const since of [String(Number(cursor) + 1), 'garbage']) {
        const feed = await sync(since)
        expect(feed.full).toBe(true)
        expect(feed.presets).toHaveLength(1)
      }
    })
  })

  describe('pushing a preset', () => {
    it('creates it under the device’s id and shows it in the web UI', async () => {
      const res = await push('phone-1', pushed('2026-03-01T09:00:00.000Z'))
      expect(res.statusCode).toBe(200)
      const body = res.json()
      expect(body.applied).toBe(true)
      expect(body.preset.id).toBe('phone-1')
      expect(body.cursor).toBe((await sync()).cursor)

      const list = await app.inject({ method: 'GET', url: '/api/presets' })
      expect(list.json().presets.map((p: { id: string }) => p.id)).toEqual(['phone-1'])
    })

    it('keeps the newer copy and answers with it either way', async () => {
      await push('phone-1', pushed('2026-03-01T09:00:00.000Z'))

      const older = await push(
        'phone-1',
        pushed('2026-03-01T08:00:00.000Z', { name: 'Older edit' }),
      )
      expect(older.json().applied).toBe(false)
      expect(older.json().preset.name).toBe('From the phone')

      // A tie keeps what the server has.
      const tie = await push('phone-1', pushed('2026-03-01T09:00:00.000Z', { name: 'Same time' }))
      expect(tie.json().applied).toBe(false)

      const newer = await push(
        'phone-1',
        pushed('2026-03-01T10:00:00.000Z', { name: 'Newer edit', rules: [] }),
      )
      expect(newer.json().applied).toBe(true)
      expect(newer.json().preset).toMatchObject({
        name: 'Newer edit',
        rules: [],
        updatedAt: '2026-03-01T10:00:00.000Z',
      })
    })

    it('loses to an edit made in the web UI since', async () => {
      const preset = await createOnWeb()
      const res = await push(preset.id, pushed('2020-01-01T00:00:00.000Z'))
      expect(res.json().applied).toBe(false)
      expect(res.json().preset.name).toBe('Morning')
    })

    it('leaves the server-only fields alone', async () => {
      const preset = await createOnWeb()
      await app.inject({
        method: 'PATCH',
        url: `/api/presets/${preset.id}`,
        payload: { ...webPreset, homekitEnabled: true },
      })

      const res = await push(
        preset.id,
        pushed('2099-01-01T00:00:00.000Z', { homekitEnabled: false }),
      )
      expect(res.json().applied).toBe(true)
      expect(res.json().preset).toMatchObject({
        name: 'From the phone',
        homekitEnabled: true,
        webhookToken: preset.webhookToken,
      })
    })

    it('takes party mode from a device that sends it, and keeps it from one that does not', async () => {
      const preset = await createOnWeb()
      const on = await push(
        preset.id,
        pushed('2099-01-01T00:00:00.000Z', { partyMode: true, partyHideExplicit: true }),
      )
      expect(on.json().preset).toMatchObject({ partyMode: true, partyHideExplicit: true })

      // An app from before party mode knows nothing of the fields.
      const older = await push(preset.id, pushed('2099-01-02T00:00:00.000Z'))
      expect(older.json().applied).toBe(true)
      expect(older.json().preset).toMatchObject({ partyMode: true, partyHideExplicit: true })
    })

    it('refuses a preset with nothing to play, as the editor does', async () => {
      const res = await push('phone-1', pushed('2026-03-01T09:00:00.000Z', { sources: [] }))
      expect(res.statusCode).toBe(400)
      expect(res.json().error).toBe('nothing_to_play')
    })

    it('needs the rules, position and timestamp', async () => {
      const { rules: _rules, ...withoutRules } = pushed('2026-03-01T09:00:00.000Z')
      expect((await push('phone-1', withoutRules)).statusCode).toBe(400)
      expect((await push('phone-1', { ...webPreset, rules: [] })).statusCode).toBe(400)
    })
  })

  describe('deleting a preset', () => {
    it('does not delete over a newer edit', async () => {
      await push('phone-1', pushed('2026-03-01T09:00:00.000Z'))
      const res = await remove('phone-1', '2026-03-01T08:00:00.000Z')
      expect(res.json().applied).toBe(false)
      expect((await sync()).presets.map((p) => p.id)).toEqual(['phone-1'])
    })

    it('deletes, and an older copy pushed afterwards stays deleted', async () => {
      await push('phone-1', pushed('2026-03-01T09:00:00.000Z'))
      const { cursor } = await sync()

      const res = await remove('phone-1', '2026-03-01T09:00:00.000Z')
      expect(res.json().applied).toBe(true)
      const feed = await sync(cursor)
      expect(feed.deletedPresetIds).toEqual([
        { id: 'phone-1', deletedAt: '2026-03-01T09:00:00.000Z' },
      ])

      const stale = await push('phone-1', pushed('2026-03-01T08:30:00.000Z'))
      expect(stale.json()).toMatchObject({ applied: false, preset: null })
    })

    it('brings it back for an edit made after the deletion', async () => {
      await push('phone-1', pushed('2026-03-01T09:00:00.000Z'))
      await remove('phone-1', '2026-03-01T10:00:00.000Z')

      const res = await push('phone-1', pushed('2026-03-01T11:00:00.000Z'))
      expect(res.json().applied).toBe(true)
      const feed = await sync()
      expect(feed.presets.map((p) => p.id)).toEqual(['phone-1'])
      expect(feed.deletedPresetIds).toEqual([])
    })

    it('remembers a deletion of a preset it never had', async () => {
      const res = await remove('elsewhere', '2026-03-01T10:00:00.000Z')
      expect(res.json().applied).toBe(true)
      const late = await push('elsewhere', pushed('2026-03-01T09:00:00.000Z'))
      expect(late.json().applied).toBe(false)
    })
  })

  describe('the blocklist', () => {
    const rule = (pattern: string) => ({ field: 'any', match: 'contains', pattern, enabled: true })
    const pushBlocklist = (pattern: string, updatedAt: string) =>
      app.inject({
        method: 'PUT',
        url: '/api/sync/blocklist',
        payload: { rules: [rule(pattern)], updatedAt },
      })

    it('keeps the newer copy', async () => {
      const first = await pushBlocklist('Kazoo', '2026-03-01T09:00:00.000Z')
      expect(first.json()).toMatchObject({
        applied: true,
        blocklist: { rules: [rule('Kazoo')], updatedAt: '2026-03-01T09:00:00.000Z' },
      })

      const older = await pushBlocklist('Banjo', '2026-03-01T08:00:00.000Z')
      expect(older.json()).toMatchObject({ applied: false, blocklist: { rules: [rule('Kazoo')] } })

      const newer = await pushBlocklist('Banjo', '2026-03-01T10:00:00.000Z')
      expect(newer.json().applied).toBe(true)
      const web = await app.inject({ method: 'GET', url: '/api/blocklist' })
      expect(web.json().rules).toEqual([rule('Banjo')])
    })

    it('loses to an edit made in the web UI since', async () => {
      await app.inject({ method: 'PUT', url: '/api/blocklist', payload: { rules: [rule('Web')] } })
      const res = await pushBlocklist('Phone', '2020-01-01T00:00:00.000Z')
      expect(res.json().applied).toBe(false)
      expect(res.json().blocklist.rules).toEqual([rule('Web')])
    })
  })

  it('tells WebSocket listeners when the counter moves', async () => {
    await app.ready()
    const socket = await app.injectWS('/api/events', { headers: { host: 'localhost' } })
    const synced = new Promise<{ cursor?: string }>((resolve) => {
      socket.on('message', (raw: Buffer) => {
        const event = JSON.parse(raw.toString())
        if (event.type === 'syncChanged') resolve(event)
      })
    })

    await createOnWeb()
    const event = await synced
    expect(event.cursor).toBe((await sync()).cursor)
    socket.terminate()
  })
})
