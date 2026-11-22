import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { loadConfig } from '../config.js'
import { createLogger } from '../logger.js'
import { buildServer } from '../server.js'
import { FakeSonosDriver } from '../sonos/fake-driver.js'
import { FakeMqttBroker, topicMatches } from './fake-broker.js'

const KITCHEN = 'RINCON_KITCHEN01400'
const BEDROOM = 'RINCON_BEDROOM01400'
const OFFICE = 'RINCON_OFFICE01400'
const LIVING = 'RINCON_LIVING01400'

const morning = {
  name: 'Morning',
  zones: [
    { zoneId: KITCHEN, volume: 30, isCoordinator: true },
    { zoneId: BEDROOM, volume: 12 },
  ],
  sources: [{ kind: 'raw_uri', ref: 'x-sonos-http:song:1.mp4', label: 'A track' }],
}

const discovery = (component: string, objectId: string) =>
  `homeassistant/${component}/slipmat/${objectId}/config`
const zoneConfig = (zoneId: string) => discovery('switch', `zone_${zoneId}_mute`)

// Fake driver, in-memory database and in-memory broker: nothing here reaches a
// real speaker or a real broker.
describe('MQTT publisher', () => {
  let driver: FakeSonosDriver
  let broker: FakeMqttBroker
  let app: Awaited<ReturnType<typeof buildServer>>

  const boot = async (env: Record<string, string> = {}) => {
    app = await buildServer({
      config: loadConfig({
        SLIPMAT_LOG_LEVEL: 'error',
        SLIPMAT_FAKE_SONOS: '1',
        SLIPMAT_DATA_DIR: ':memory:',
        SLIPMAT_MQTT_URL: 'mqtt://user:hunter2@broker:1883',
        ...env,
      }),
      logger: createLogger({ logLevel: 'error' }),
      driver,
      mqttConnect: broker.connect,
    })
    await broker.settle()
  }

  beforeEach(() => {
    driver = new FakeSonosDriver({ tvZoneIds: [LIVING] })
    broker = new FakeMqttBroker()
  })

  afterEach(async () => {
    vi.useRealTimers()
    await app?.close()
  })

  const createPreset = async (overrides: Record<string, unknown> = {}) => {
    const res = await app.inject({
      method: 'POST',
      url: '/api/presets',
      payload: { ...morning, ...overrides },
    })
    expect(res.statusCode).toBe(201)
    await broker.settle()
    return res.json().preset as { id: string; name: string }
  }

  const command = async (topic: string, payload: string) => {
    broker.publish(topic, payload)
    await broker.settle()
  }

  describe('connecting', () => {
    beforeEach(() => boot())

    it('hands credentials to the client separately from the URL', () => {
      const { options } = broker.clients[0]
      expect(options.url).toBe('mqtt://broker:1883')
      expect(options.username).toBe('user')
      expect(options.password).toBe('hunter2')
    })

    it('announces itself online, with a will that says offline', () => {
      expect(broker.retained.get('slipmat/status')).toBe('online')
      expect(broker.clients[0].options.will).toEqual({
        topic: 'slipmat/status',
        payload: 'offline',
      })

      broker.clients[0].drop()
      expect(broker.retained.get('slipmat/status')).toBe('offline')
    })

    it('reports itself connected to the settings page', async () => {
      const res = await app.inject({ method: 'GET', url: '/api/mqtt' })
      expect(res.json()).toEqual({ enabled: true, connected: true, broker: 'mqtt://broker:1883' })
    })
  })

  describe('discovery', () => {
    beforeEach(() => boot())

    it('publishes Pause All, Mute All and a mute switch for every room', () => {
      const pause = broker.json(discovery('button', 'pause_all'))
      expect(pause).toMatchObject({
        name: 'Pause All Music',
        unique_id: 'slipmat_pause_all',
        command_topic: 'slipmat/pause_all/press',
        availability_topic: 'slipmat/status',
        device: { identifiers: ['slipmat'], name: 'Slipmat' },
      })

      expect(broker.json(discovery('switch', 'mute_all'))).toMatchObject({
        unique_id: 'slipmat_mute_all',
        state_topic: 'slipmat/mute_all/state',
      })
      expect(broker.retained.get('slipmat/mute_all/state')).toBe('OFF')

      for (const zoneId of [KITCHEN, BEDROOM, OFFICE, LIVING]) {
        expect(broker.json(zoneConfig(zoneId))).toMatchObject({
          unique_id: `slipmat_zone_${zoneId}_mute`,
          command_topic: `slipmat/zone/${zoneId}/mute/set`,
          availability_mode: 'all',
        })
        expect(broker.retained.get(`slipmat/zone/${zoneId}/availability`)).toBe('online')
        expect(broker.retained.get(`slipmat/zone/${zoneId}/mute/state`)).toBe('OFF')
      }
      expect(broker.json(zoneConfig(KITCHEN))?.name).toBe('Kitchen Mute')
    })

    it('adds, renames and removes a preset switch, keyed by id', async () => {
      const preset = await createPreset()
      const topic = discovery('switch', `preset_${preset.id}`)
      expect(broker.json(topic)).toMatchObject({
        name: 'Morning',
        unique_id: `slipmat_preset_${preset.id}`,
        command_topic: `slipmat/preset/${preset.id}/set`,
      })
      expect(broker.retained.get(`slipmat/preset/${preset.id}/state`)).toBe('OFF')

      await app.inject({
        method: 'PATCH',
        url: `/api/presets/${preset.id}`,
        payload: { ...morning, name: 'Breakfast' },
      })
      await broker.settle()
      expect(broker.json(topic)?.name).toBe('Breakfast')

      await app.inject({ method: 'DELETE', url: `/api/presets/${preset.id}` })
      await broker.settle()
      expect(broker.retained.has(topic)).toBe(false)
      expect(broker.retained.has(`slipmat/preset/${preset.id}/state`)).toBe(false)
    })

    it('does not resend a config that has not changed', async () => {
      const before = broker.log.length
      driver.setUnreachable(OFFICE, true)
      await new Promise((resolve) => setTimeout(resolve, 150))
      await broker.settle()
      const sent = broker.log.slice(before)
      expect(sent.map((entry) => entry.topic)).toContain(`slipmat/zone/${OFFICE}/availability`)
      expect(sent.filter((entry) => entry.topic.endsWith('/config'))).toEqual([])
    })

    it('republishes everything when Home Assistant restarts', async () => {
      const before = broker.log.length
      await command('homeassistant/status', 'online')
      const configs = broker.log.slice(before).filter((entry) => entry.topic.endsWith('/config'))
      expect(configs.length).toBeGreaterThanOrEqual(6)
    })

    it('brings current entities back after the device is deleted in Home Assistant', async () => {
      // Deleting an MQTT device in HA clears its retained discovery topics.
      broker.publish(zoneConfig(KITCHEN), '', true)
      broker.publish(discovery('switch', 'mute_all'), '', true)
      await broker.settle()
      expect(broker.json(zoneConfig(KITCHEN))?.name).toBe('Kitchen Mute')
      expect(broker.retained.has(discovery('switch', 'mute_all'))).toBe(true)
    })
  })

  describe('left over from an earlier run', () => {
    it('removes a preset that was deleted while Slipmat was away', async () => {
      const stale = discovery('switch', 'preset_gone')
      broker.retained.set(
        stale,
        JSON.stringify({
          name: 'Gone',
          command_topic: 'slipmat/preset/gone/set',
          state_topic: 'slipmat/preset/gone/state',
        }),
      )
      broker.retained.set('slipmat/preset/gone/state', 'ON')
      await boot()
      expect(broker.retained.has(stale)).toBe(false)
      expect(broker.retained.has('slipmat/preset/gone/state')).toBe(false)
    })

    it('keeps a room that is missing right now, unavailable, under its old name', async () => {
      const ATTIC = 'RINCON_ATTIC01400'
      broker.retained.set(
        zoneConfig(ATTIC),
        JSON.stringify({ name: 'Attic Mute', command_topic: `slipmat/zone/${ATTIC}/mute/set` }),
      )
      await boot()
      expect(broker.json(zoneConfig(ATTIC))?.name).toBe('Attic Mute')
      expect(broker.retained.get(`slipmat/zone/${ATTIC}/availability`)).toBe('offline')

      await command(`slipmat/zone/${ATTIC}/mute/set`, 'ON')
      expect(driver.calls.filter((call) => call.method === 'setMute')).toEqual([])
    })

    it('forgets that room once the device is deleted in Home Assistant', async () => {
      const ATTIC = 'RINCON_ATTIC01400'
      broker.retained.set(
        zoneConfig(ATTIC),
        JSON.stringify({ name: 'Attic Mute', command_topic: `slipmat/zone/${ATTIC}/mute/set` }),
      )
      await boot()

      broker.publish(zoneConfig(ATTIC), '', true)
      broker.publish(zoneConfig(KITCHEN), '', true)
      await broker.settle()

      expect(broker.retained.has(zoneConfig(ATTIC))).toBe(false)
      expect(broker.retained.has(`slipmat/zone/${ATTIC}/availability`)).toBe(false)
      // A room that's here right now comes straight back.
      expect(broker.retained.has(zoneConfig(KITCHEN))).toBe(true)
    })

    it('ignores a retained command, which would replay on every reconnect', async () => {
      // Live deliveries arrive without the retain flag; this is the copy a
      // broker hands over on subscribe.
      broker.retained.set('slipmat/mute_all/set', 'ON')
      await boot()
      expect(driver.calls.filter((call) => call.method === 'setMute')).toEqual([])
    })

    it('leaves other devices on the same broker alone', async () => {
      const other = 'homeassistant/switch/kitchen_lights/light/config'
      broker.retained.set(other, JSON.stringify({ name: 'Lights' }))
      await boot()
      expect(broker.retained.has(other)).toBe(true)
    })
  })

  describe('commands', () => {
    beforeEach(() => boot())

    it('starts and stops a preset, and reports it', async () => {
      const preset = await createPreset()

      await command(`slipmat/preset/${preset.id}/set`, 'ON')
      expect(broker.retained.get(`slipmat/preset/${preset.id}/state`)).toBe('ON')
      const status = await app.inject({ method: 'GET', url: `/api/presets/${preset.id}` })
      expect(status.json().status.active).toBe(true)

      await command(`slipmat/preset/${preset.id}/set`, 'OFF')
      expect(broker.retained.get(`slipmat/preset/${preset.id}/state`)).toBe('OFF')
    })

    it('treats a repeated ON as the engine does: a no-op, not a reshuffle', async () => {
      const preset = await createPreset()
      await command(`slipmat/preset/${preset.id}/set`, 'ON')
      const calls = driver.calls.length
      await command(`slipmat/preset/${preset.id}/set`, 'ON')
      expect(driver.calls.slice(calls).filter((call) => call.method === 'play')).toEqual([])
    })

    it('pauses all music and turns the preset off with it', async () => {
      const preset = await createPreset()
      await command(`slipmat/preset/${preset.id}/set`, 'ON')

      await command('slipmat/pause_all/press', 'PRESS')

      expect(broker.retained.get(`slipmat/preset/${preset.id}/state`)).toBe('OFF')
      // TV audio is left alone, as everywhere else.
      expect(driver.calls.some((call) => call.method === 'pause' && call.args[0] === LIVING)).toBe(
        false,
      )
    })

    it('mutes and unmutes everything', async () => {
      await command('slipmat/mute_all/set', 'ON')
      expect(broker.retained.get('slipmat/mute_all/state')).toBe('ON')
      expect(broker.retained.get(`slipmat/zone/${LIVING}/mute/state`)).toBe('ON')

      await command('slipmat/mute_all/set', 'OFF')
      expect(broker.retained.get('slipmat/mute_all/state')).toBe('OFF')
      expect(broker.retained.get(`slipmat/zone/${KITCHEN}/mute/state`)).toBe('OFF')
    })

    it('mutes one room and follows mutes made elsewhere', async () => {
      await command(`slipmat/zone/${KITCHEN}/mute/set`, 'ON')
      expect(driver.calls).toContainEqual({ method: 'setMute', args: [KITCHEN, true] })
      expect(broker.retained.get(`slipmat/zone/${KITCHEN}/mute/state`)).toBe('ON')
      expect(broker.retained.get(`slipmat/zone/${OFFICE}/mute/state`)).toBe('OFF')

      await app.inject({
        method: 'POST',
        url: `/api/zones/${OFFICE}/mute`,
        payload: { muted: true },
      })
      await new Promise((resolve) => setTimeout(resolve, 150))
      await broker.settle()
      expect(broker.retained.get(`slipmat/zone/${OFFICE}/mute/state`)).toBe('ON')
    })

    it('marks an offline room unavailable and leaves it alone', async () => {
      driver.setUnreachable(OFFICE, true)
      await new Promise((resolve) => setTimeout(resolve, 150))
      await broker.settle()
      expect(broker.retained.get(`slipmat/zone/${OFFICE}/availability`)).toBe('offline')
      expect(broker.retained.has(zoneConfig(OFFICE))).toBe(true)

      await command(`slipmat/zone/${OFFICE}/mute/set`, 'ON')
      expect(driver.calls.filter((call) => call.method === 'setMute')).toEqual([])

      driver.setUnreachable(OFFICE, false)
      await new Promise((resolve) => setTimeout(resolve, 150))
      await broker.settle()
      expect(broker.retained.get(`slipmat/zone/${OFFICE}/availability`)).toBe('online')
    })

    it('ignores payloads it does not understand', async () => {
      await command(`slipmat/zone/${KITCHEN}/mute/set`, 'maybe')
      await command('slipmat/preset/no-such-preset/set', 'ON')
      expect(driver.calls.filter((call) => call.method !== 'snapshot')).toEqual([])
    })
  })

  describe('a broker that goes away', () => {
    it('starts without one, and catches up once it appears', async () => {
      broker.stop()
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
      await boot()
      expect(broker.retained.size).toBe(0)
      const health = await app.inject({ method: 'GET', url: '/api/health' })
      expect(health.statusCode).toBe(200)

      broker.start()
      await vi.advanceTimersByTimeAsync(1000)
      vi.useRealTimers()
      await broker.settle()

      expect(broker.retained.get('slipmat/status')).toBe('online')
      expect(broker.retained.has(discovery('switch', 'mute_all'))).toBe(true)
    })

    it('backs off between attempts and republishes on reconnect', async () => {
      await boot()
      const client = broker.clients[0]
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })

      broker.stop()
      broker.retained.clear() // a broker restarted without persistence
      const attemptsBefore = client.attempts
      // 1s, 2s, 4s, 8s: four attempts in the first 15 seconds, not fifteen.
      for (let second = 0; second < 15; second++) {
        await vi.advanceTimersByTimeAsync(1000)
        await new Promise((resolve) => setImmediate(resolve))
      }
      expect(client.attempts - attemptsBefore).toBe(4)

      broker.start()
      await vi.advanceTimersByTimeAsync(16_000)
      vi.useRealTimers()
      await broker.settle()

      expect(client.connected).toBe(true)
      expect(broker.retained.get('slipmat/status')).toBe('online')
      expect(broker.retained.get(`slipmat/zone/${KITCHEN}/mute/state`)).toBe('OFF')
    })

    it('says offline on a clean shutdown', async () => {
      await boot()
      await app.close()
      expect(broker.retained.get('slipmat/status')).toBe('offline')
    })
  })

  describe('custom topics', () => {
    it('uses the base topic for state and the device id, and the prefix for discovery', async () => {
      await boot({ SLIPMAT_MQTT_BASE_TOPIC: 'home/sonos', SLIPMAT_MQTT_DISCOVERY_PREFIX: 'ha' })
      expect(broker.retained.get('home/sonos/status')).toBe('online')
      expect(broker.json('ha/switch/home_sonos/mute_all/config')).toMatchObject({
        unique_id: 'home_sonos_mute_all',
        command_topic: 'home/sonos/mute_all/set',
      })
    })
  })
})

describe('topicMatches', () => {
  it('handles single and multi-level wildcards', () => {
    expect(topicMatches('a/+/c', 'a/b/c')).toBe(true)
    expect(topicMatches('a/+/c', 'a/b/d')).toBe(false)
    expect(topicMatches('a/#', 'a/b/c')).toBe(true)
    expect(topicMatches('a/+', 'a/b/c')).toBe(false)
  })
})
