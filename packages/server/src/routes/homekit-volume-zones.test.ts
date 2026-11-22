import { mkdtempSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { afterEach, describe, expect, it } from 'vitest'
import { loadConfig } from '../config.js'
import { createLogger } from '../logger.js'
import { buildServer } from '../server.js'
import { FakeSonosDriver } from '../sonos/fake-driver.js'

const KITCHEN = 'RINCON_KITCHEN01400'
const OFFICE = 'RINCON_OFFICE01400'
const LIVING = 'RINCON_LIVING01400'

type SavedZone = { zoneId: string; zoneName: string }

// Fake driver only — nothing here reaches a real speaker.
describe('HomeKit volume dimmer selection', () => {
  const apps: Awaited<ReturnType<typeof buildServer>>[] = []

  const boot = async (dataDir = ':memory:', driver = new FakeSonosDriver()) => {
    const app = await buildServer({
      config: loadConfig({
        SLIPMAT_LOG_LEVEL: 'error',
        SLIPMAT_FAKE_SONOS: '1',
        SLIPMAT_DATA_DIR: dataDir,
      }),
      logger: createLogger({ logLevel: 'error' }),
      driver,
    })
    apps.push(app)
    return app
  }

  afterEach(async () => {
    for (const app of apps.splice(0)) await app.close()
  })

  const homekit = async (app: Awaited<ReturnType<typeof buildServer>>) =>
    (await app.inject({ method: 'GET', url: '/api/homekit' })).json() as {
      muteZones: SavedZone[]
      volumeZones: SavedZone[]
    }

  const choose = (app: Awaited<ReturnType<typeof buildServer>>, zoneIds: string[]) =>
    app.inject({ method: 'PUT', url: '/api/homekit/volume-zones', payload: { zoneIds } })

  it('starts empty and stores the chosen rooms with their names, once each', async () => {
    const app = await boot()
    expect((await homekit(app)).volumeZones).toEqual([])

    const res = await choose(app, [LIVING, OFFICE, LIVING])
    expect(res.statusCode).toBe(200)
    expect(res.json().volumeZones.map((zone: SavedZone) => zone.zoneId)).toEqual([LIVING, OFFICE])

    const saved = (await homekit(app)).volumeZones
    expect(saved.map((zone) => zone.zoneId)).toEqual([LIVING, OFFICE])
    expect(saved[0]?.zoneName).toBeTruthy()
  })

  it('is kept apart from the mute switches', async () => {
    const app = await boot()
    await app.inject({
      method: 'PUT',
      url: '/api/homekit/mute-zones',
      payload: { zoneIds: [KITCHEN] },
    })
    await choose(app, [LIVING])

    const info = await homekit(app)
    expect(info.muteZones.map((zone) => zone.zoneId)).toEqual([KITCHEN])
    expect(info.volumeZones.map((zone) => zone.zoneId)).toEqual([LIVING])

    await choose(app, [])
    expect((await homekit(app)).muteZones).toHaveLength(1)
  })

  it('rejects a room it has never seen, and a malformed body', async () => {
    const app = await boot()
    expect((await choose(app, ['RINCON_NOPE'])).statusCode).toBe(400)
    expect(
      (await app.inject({ method: 'PUT', url: '/api/homekit/volume-zones', payload: {} }))
        .statusCode,
    ).toBe(400)
    expect((await homekit(app)).volumeZones).toEqual([])
  })

  it('survives a restart, and keeps an offline room by its saved name', async () => {
    // One data directory across both boots, as a real restart would have.
    const dataDir = mkdtempSync(join(tmpdir(), 'slipmat-volume-zones-'))
    const before = await boot(dataDir)
    await choose(before, [LIVING])
    const livingName = (await homekit(before)).volumeZones[0]?.zoneName
    await before.close()

    // The living room is unplugged when the server comes back.
    const after = await boot(
      dataDir,
      new FakeSonosDriver({ zones: [{ id: KITCHEN, name: 'Kitchen' }] }),
    )
    expect((await homekit(after)).volumeZones).toEqual([{ zoneId: LIVING, zoneName: livingName }])

    const res = await choose(after, [LIVING, KITCHEN])
    expect(res.statusCode).toBe(200)
    expect(res.json().volumeZones).toEqual([
      { zoneId: LIVING, zoneName: livingName },
      { zoneId: KITCHEN, zoneName: 'Kitchen' },
    ])
  })
})
