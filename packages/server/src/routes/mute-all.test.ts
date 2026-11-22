import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { loadConfig } from '../config.js'
import { createLogger } from '../logger.js'
import { isEverythingMuted } from '../presets/mute-all.js'
import { buildServer } from '../server.js'
import { FakeSonosDriver } from '../sonos/fake-driver.js'

const KITCHEN = 'RINCON_KITCHEN01400'
const OFFICE = 'RINCON_OFFICE01400'
const LIVING = 'RINCON_LIVING01400'

type ZoneJson = { id: string; muted: boolean }

// Fake driver and in-memory database only — nothing here reaches a real speaker.
describe('mute all', () => {
  let driver: FakeSonosDriver
  let app: Awaited<ReturnType<typeof buildServer>>

  beforeEach(async () => {
    driver = new FakeSonosDriver({ tvZoneIds: [LIVING] })
    app = await buildServer({
      config: loadConfig({
        SLIPMAT_LOG_LEVEL: 'error',
        SLIPMAT_FAKE_SONOS: '1',
        SLIPMAT_DATA_DIR: ':memory:',
      }),
      logger: createLogger({ logLevel: 'error' }),
      driver,
    })
  })

  afterEach(async () => {
    await app.close()
  })

  const zones = async (): Promise<ZoneJson[]> =>
    (await app.inject({ method: 'GET', url: '/api/system' })).json().zones

  it('mutes every room, TV included, then unmutes them all', async () => {
    const muted = await app.inject({
      method: 'POST',
      url: '/api/mute-all',
      payload: { muted: true },
    })
    expect(muted.statusCode).toBe(200)
    expect(muted.json().changedZoneIds).toContain(LIVING)
    expect((await zones()).every((zone) => zone.muted)).toBe(true)

    await app.inject({ method: 'POST', url: '/api/mute-all', payload: { muted: false } })
    expect((await zones()).some((zone) => zone.muted)).toBe(false)
  })

  it('only touches rooms that need changing', async () => {
    await app.inject({
      method: 'POST',
      url: `/api/zones/${KITCHEN}/mute`,
      payload: { muted: true },
    })
    driver.calls.length = 0

    const res = await app.inject({ method: 'POST', url: '/api/mute-all', payload: { muted: true } })

    expect(res.json().changedZoneIds).not.toContain(KITCHEN)
    expect(driver.calls.filter((call) => call.args[0] === KITCHEN)).toHaveLength(0)
  })

  it('carries on past an unreachable room and reports it', async () => {
    driver.setUnreachable(OFFICE, true)

    const res = await app.inject({ method: 'POST', url: '/api/mute-all', payload: { muted: true } })

    expect(res.json().failedZoneIds).toEqual([OFFICE])
    expect(res.json().changedZoneIds).toContain(KITCHEN)
  })

  it('rejects a body without a muted flag', async () => {
    const res = await app.inject({ method: 'POST', url: '/api/mute-all', payload: {} })
    expect(res.statusCode).toBe(400)
  })

  describe('webhook', () => {
    const webhook = async (query = '') => {
      const { token } = (await app.inject({ method: 'GET', url: '/api/mute-all/token' })).json()
      return app.inject({ method: 'GET', url: `/api/webhooks/${token}${query}` })
    }

    it('has its own stable token, distinct from Pause All', async () => {
      const mute = (await app.inject({ method: 'GET', url: '/api/mute-all/token' })).json().token
      const again = (await app.inject({ method: 'GET', url: '/api/mute-all/token' })).json().token
      const pause = (await app.inject({ method: 'GET', url: '/api/pause-all/token' })).json().token
      expect(mute).toMatch(/^[A-Za-z0-9_-]{20,}$/)
      expect(again).toBe(mute)
      expect(mute).not.toBe(pause)
    })

    it('mutes by default, unmutes on stop, and flips on toggle', async () => {
      expect((await webhook()).json().muted).toBe(true)
      expect((await zones()).every((zone) => zone.muted)).toBe(true)

      expect((await webhook('?action=stop')).json().muted).toBe(false)
      expect((await zones()).some((zone) => zone.muted)).toBe(false)

      expect((await webhook('?action=toggle')).json().muted).toBe(true)
      expect((await webhook('?action=toggle')).json().muted).toBe(false)
    })

    it('stops answering to a regenerated token', async () => {
      const { token } = (await app.inject({ method: 'GET', url: '/api/mute-all/token' })).json()
      await app.inject({ method: 'POST', url: '/api/mute-all/regenerate-token' })
      const res = await app.inject({ method: 'GET', url: `/api/webhooks/${token}` })
      expect(res.statusCode).toBe(404)
    })
  })

  describe('HomeKit mute switch selection', () => {
    it('starts empty and stores the chosen rooms with their names', async () => {
      expect((await app.inject({ method: 'GET', url: '/api/homekit' })).json().muteZones).toEqual(
        [],
      )

      const res = await app.inject({
        method: 'PUT',
        url: '/api/homekit/mute-zones',
        payload: { zoneIds: [KITCHEN, OFFICE, KITCHEN] },
      })
      expect(res.statusCode).toBe(200)

      const saved = (await app.inject({ method: 'GET', url: '/api/homekit' })).json().muteZones
      expect(saved.map((zone: { zoneId: string }) => zone.zoneId)).toEqual([KITCHEN, OFFICE])
      expect(saved[0].zoneName).toBeTruthy()
    })

    it('rejects a room it has never seen', async () => {
      const res = await app.inject({
        method: 'PUT',
        url: '/api/homekit/mute-zones',
        payload: { zoneIds: ['RINCON_NOPE'] },
      })
      expect(res.statusCode).toBe(400)
    })
  })
})

describe('isEverythingMuted', () => {
  const zone = (muted: boolean, unreachable = false) => ({ muted, unreachable })

  it('ignores unreachable rooms', () => {
    expect(isEverythingMuted({ zones: [zone(true), zone(false, true)] as never })).toBe(true)
  })

  it('is false with one room still audible', () => {
    expect(isEverythingMuted({ zones: [zone(true), zone(false)] as never })).toBe(false)
  })

  it('is false when nothing is reachable', () => {
    expect(isEverythingMuted({ zones: [zone(true, true)] as never })).toBe(false)
  })
})
