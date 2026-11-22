import * as hap from '@homebridge/hap-nodejs'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { FakeSonosDriver } from '../sonos/fake-driver.js'
import { SystemStateStore } from '../state/store.js'
import { buildVolumeDimmer, type VolumeDimmer } from './volume-dimmer.js'

const LIVING = 'RINCON_LIVING01400'
const KITCHEN = 'RINCON_KITCHEN01400'
// HAP hands a handler's HapStatusError back as its status code.
const NO_RESPONSE = -70402

const { Characteristic, Service } = hap

// Real HAP characteristics, never published, over the fake driver: nothing here
// is advertised on the network or reaches a real speaker.
describe('HomeKit volume dimmer', () => {
  let driver: FakeSonosDriver
  let store: SystemStateStore
  let dimmer: VolumeDimmer
  const logger = { warn: vi.fn() }

  const characteristic = (type: typeof Characteristic.On | typeof Characteristic.Brightness) => {
    const service = dimmer.accessory.getService(Service.Lightbulb)
    if (!service) throw new Error('no lightbulb service')
    return service.getCharacteristic(type)
  }
  const on = () => characteristic(Characteristic.On)
  const brightness = () => characteristic(Characteristic.Brightness)
  const zone = (id = LIVING) => {
    const found = store.current.zones.find((candidate) => candidate.id === id)
    if (!found) throw new Error(`no zone ${id}`)
    return found
  }

  beforeEach(async () => {
    driver = new FakeSonosDriver({ tvZoneIds: [LIVING] })
    await driver.start()
    store = new SystemStateStore(driver)
    logger.warn.mockClear()
    dimmer = buildVolumeDimmer({
      hap,
      zoneId: LIVING,
      zoneName: 'Living Room',
      driver,
      store,
      logger,
    })
    // As the bridge wires it.
    store.on('change', () => dimmer.push())
    driver.calls.length = 0
  })

  afterEach(async () => {
    store.close()
    await driver.stop()
  })

  it('is a lightbulb named after the room, starting at the room’s volume', async () => {
    const service = dimmer.accessory.getService(Service.Lightbulb)
    expect(service?.getCharacteristic(Characteristic.Name).value).toBe('Living Room Volume')
    expect(await brightness().handleGetRequest()).toBe(25)
    expect(await on().handleGetRequest()).toBe(true)
    expect(brightness().props).toMatchObject({ minValue: 0, maxValue: 100, minStep: 1 })
  })

  it('sets the room’s own volume from Brightness and leaves mute alone', async () => {
    await driver.setMute(LIVING, true)
    store.refresh()
    driver.calls.length = 0

    await brightness().handleSetRequest(30)

    expect(driver.calls).toEqual([{ method: 'setVolume', args: [LIVING, 30] }])
    expect(zone()).toMatchObject({ volume: 30, muted: true })
    expect(on().value).toBe(false)
  })

  it('takes zero as a volume, and keeps anything else within 0–100', async () => {
    await brightness().handleSetRequest(0)
    expect(zone().volume).toBe(0)

    await brightness().handleSetRequest(150)
    expect(zone().volume).toBe(100)
  })

  it('mutes when turned off and unmutes when turned on', async () => {
    await on().handleSetRequest(false)
    expect(zone().muted).toBe(true)

    await on().handleSetRequest(true)
    expect(zone().muted).toBe(false)
    expect(driver.calls.map((call) => call.method)).toEqual(['setMute', 'setMute'])
  })

  it('comes out unmuted at the scene’s level when a scene writes On and Brightness together', async () => {
    await driver.setMute(LIVING, true)
    store.refresh()

    // HAP runs the writes in one request concurrently, so try both orders.
    await Promise.all([on().handleSetRequest(true), brightness().handleSetRequest(40)])
    expect(zone()).toMatchObject({ volume: 40, muted: false })

    await driver.setMute(LIVING, true)
    store.refresh()
    await Promise.all([brightness().handleSetRequest(45), on().handleSetRequest(true)])
    expect(zone()).toMatchObject({ volume: 45, muted: false })

    expect(brightness().value).toBe(45)
    expect(on().value).toBe(true)
  })

  it('holds back volume pushes while its own volume write is on the way', async () => {
    await driver.setMute(LIVING, true)
    store.refresh()
    // A real speaker takes a moment to answer; hold the volume write open.
    let release = () => {}
    const realSetVolume = driver.setVolume.bind(driver)
    vi.spyOn(driver, 'setVolume').mockImplementation(async (zoneId, volume) => {
      await new Promise<void>((resolve) => {
        release = resolve
      })
      await realSetVolume(zoneId, volume)
    })
    const pushed = vi.spyOn(brightness(), 'updateValue')

    const volumeWrite = brightness().handleSetRequest(40)
    // The scene's unmute lands first and refreshes the store, and a late event
    // from an earlier drag of the slider reports 30 meanwhile.
    await on().handleSetRequest(true)
    await realSetVolume(LIVING, 30)
    store.refresh()
    expect(pushed).not.toHaveBeenCalled()
    expect(on().value).toBe(true)

    release()
    await volumeWrite
    expect(zone()).toMatchObject({ volume: 40, muted: false })
    expect(brightness().value).toBe(40)
    expect(pushed.mock.calls.map(([value]) => value)).not.toContain(30)
  })

  it('pushes volume and mute changed from outside', async () => {
    const pushed = vi.spyOn(brightness(), 'updateValue')

    // The Sonos app, a TV remote or Slipmat's own slider.
    await driver.setVolume(LIVING, 55)
    await driver.setMute(LIVING, true)
    store.refresh()

    expect(brightness().value).toBe(55)
    expect(on().value).toBe(false)
    expect(pushed).toHaveBeenCalledTimes(1)

    // Another room changing is no news to this one.
    await driver.setVolume(KITCHEN, 10)
    store.refresh()
    expect(pushed).toHaveBeenCalledTimes(1)
  })

  describe('while the room is offline', () => {
    beforeEach(() => {
      driver.setUnreachable(LIVING, true)
      store.refresh()
      driver.calls.length = 0
    })

    it('reports No Response', async () => {
      await expect(brightness().handleGetRequest()).rejects.toBe(NO_RESPONSE)
      await expect(on().handleGetRequest()).rejects.toBe(NO_RESPONSE)
    })

    it('ignores writes with a warning', async () => {
      await expect(brightness().handleSetRequest(40)).rejects.toBe(NO_RESPONSE)
      await expect(on().handleSetRequest(false)).rejects.toBe(NO_RESPONSE)

      expect(driver.calls).toEqual([])
      expect(logger.warn).toHaveBeenCalledTimes(2)
    })

    it('picks up where it left off once the room is back', async () => {
      driver.setUnreachable(LIVING, false)
      await driver.setVolume(LIVING, 33)
      store.refresh()

      expect(await brightness().handleGetRequest()).toBe(33)
      expect(brightness().value).toBe(33)
    })
  })

  it('follows a room rename', async () => {
    // The fake has no rename, so build one with a stale name and let a push fix it.
    const renamed = buildVolumeDimmer({
      hap,
      zoneId: KITCHEN,
      zoneName: 'Old Kitchen',
      driver,
      store,
      logger,
    })
    const name = renamed.accessory
      .getService(Service.Lightbulb)
      ?.getCharacteristic(Characteristic.Name).value
    expect(name).toBe(`${zone(KITCHEN).name} Volume`)
  })
})
