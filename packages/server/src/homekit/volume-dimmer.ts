import type { SonosDriver } from '../sonos/driver.js'
import type { SystemStateStore } from '../state/store.js'

type Hap = typeof import('@homebridge/hap-nodejs')
type HapAccessory = InstanceType<Hap['Accessory']>

/** Structural, so tests can watch the warnings without a real pino instance. */
type MinimalLogger = {
  warn(obj: object, msg?: string): void
}

export type VolumeDimmerDeps = {
  /** Passed in rather than imported, so the HAP library still loads only when enabled. */
  hap: Hap
  zoneId: string
  zoneName: string
  driver: SonosDriver
  store: SystemStateStore
  logger: MinimalLogger
}

export type VolumeDimmer = {
  accessory: HapAccessory
  /** Push the room's current volume, mute and name to HomeKit. */
  push(): void
}

/** See bridge.ts: HAP's const enums can't be read at runtime. */
const HAP_SERVICE_COMMUNICATION_FAILURE = -70402

export const volumeDimmerName = (zoneName: string) => `${zoneName} Volume`

/**
 * A room's volume as a HomeKit Lightbulb, so a Home automation can set it to
 * a level ("TV switches to the Xbox: Living Room to 40"). HomeKit has no
 * volume accessory the Home app automates well, and a dimmer is the usual
 * stand-in.
 *
 * - Brightness is the room's volume, 0–100. Writing it sets the volume and
 *   leaves mute alone, the same as the volume slider in the app.
 * - On is "not muted". Turning the light off mutes the room and turning it on
 *   unmutes it, so the Home app's tile reads off while the room is silent.
 *
 * A Home scene set to "on, 40%" writes both in the same request, which comes
 * out as unmuted at 40 whichever order HAP runs them in. Brightness on its own
 * deliberately doesn't unmute: something that only meant to adjust the level
 * of a muted room shouldn't make it blare.
 *
 * This is the room's own volume, not its group's, which is also what the
 * per-room sliders in the app set. A stereo pair or a soundbar with surrounds
 * is one zone, so it moves as one.
 */
export function buildVolumeDimmer(deps: VolumeDimmerDeps): VolumeDimmer {
  const { hap, zoneId, driver, store, logger } = deps
  const { Accessory, Characteristic, Service, uuid } = hap

  const name = volumeDimmerName(deps.zoneName)
  // Keyed by the zone's device id, which survives restarts and room renames.
  const accessory = new Accessory(name, uuid.generate(`slipmat:volume:${zoneId}`))
  const service = accessory.addService(Service.Lightbulb, name)
  const on = service.getCharacteristic(Characteristic.On)
  const brightness = service
    .getCharacteristic(Characteristic.Brightness)
    // The defaults already, but stated: zero is a real volume, and Sonos only
    // takes whole numbers.
    .setProps({ minValue: 0, maxValue: 100, minStep: 1 })

  /**
   * Writes from HomeKit still on their way to the speaker. HAP never calls a
   * set handler for a value we push, so there's no loop as such, but while a
   * write is going any push for that characteristic is about to be out of
   * date: a late speaker event from an earlier step of a slider drag would
   * yank the Home app's slider back before the new value lands. So pushes
   * wait until the write is done, and then send the speaker's real state.
   */
  const inFlight = { muted: 0, volume: 0 }

  const reachableZone = (write?: { characteristic: string; value: unknown }) => {
    const zone = store.current.zones.find((candidate) => candidate.id === zoneId)
    // Kept rather than removed while the room is offline — removing an
    // accessory silently breaks every automation that uses it.
    if (!zone || zone.unreachable) {
      if (write) logger.warn({ zoneId, ...write }, 'homekit volume dimmer: room is offline')
      throw new hap.HapStatusError(HAP_SERVICE_COMMUNICATION_FAILURE)
    }
    return zone
  }

  const write = async (kind: keyof typeof inFlight, value: unknown, run: () => Promise<void>) => {
    reachableZone({ characteristic: kind, value })
    inFlight[kind] += 1
    try {
      await run()
    } catch (err) {
      logger.warn({ err, zoneId, [kind]: value }, 'homekit volume dimmer failed')
      throw new hap.HapStatusError(HAP_SERVICE_COMMUNICATION_FAILURE)
    } finally {
      inFlight[kind] -= 1
    }
    store.refresh()
  }

  on.onGet(() => !reachableZone().muted).onSet((value) =>
    write('muted', !value, () => driver.setMute(zoneId, !value)),
  )

  brightness
    .onGet(() => reachableZone().volume)
    .onSet((value) => {
      // HAP checks a controller's write against the props, but not every path
      // into a handler goes through that check.
      const volume = Math.min(100, Math.max(0, Math.round(Number(value) || 0)))
      return write('volume', volume, () => driver.setVolume(zoneId, volume))
    })

  const push = () => {
    const zone = store.current.zones.find((candidate) => candidate.id === zoneId)
    if (!zone || zone.unreachable) return
    // Only on a real change, so the Home app isn't sent an event for every
    // unrelated update to the household.
    if (inFlight.muted === 0 && on.value !== !zone.muted) on.updateValue(!zone.muted)
    if (inFlight.volume === 0 && brightness.value !== zone.volume) {
      brightness.updateValue(zone.volume)
    }
    const name = volumeDimmerName(zone.name)
    if (service.getCharacteristic(Characteristic.Name).value !== name) {
      service.updateCharacteristic(Characteristic.Name, name)
    }
  }

  push()
  return { accessory, push }
}
