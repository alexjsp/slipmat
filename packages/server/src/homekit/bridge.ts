import { mkdirSync } from 'node:fs'
import { join } from 'node:path'
import type { Config } from '../config.js'
import type { Logger } from '../logger.js'
import type { ActivationEngine } from '../presets/activate.js'
import { isEverythingMuted, muteAll } from '../presets/mute-all.js'
import { pauseAllMusic } from '../presets/pause-all.js'
import type { PresetRepository } from '../presets/repository.js'
import type { SettingsStore } from '../settings.js'
import type { SonosDriver } from '../sonos/driver.js'
import type { SystemStateStore } from '../state/store.js'
import { buildVolumeDimmer, type VolumeDimmer } from './volume-dimmer.js'

export type HomeKitDeps = {
  config: Config
  logger: Logger
  repo: PresetRepository
  engine: ActivationEngine
  driver: SonosDriver
  store: SystemStateStore
  /** Which rooms get their own mute switch and volume dimmer. */
  settings: SettingsStore
  /** The configured PIN, or the generated one kept in settings. */
  pincode: string
}

export type HomeKitBridge = {
  /** Re-sync accessories after presets or per-room accessories are added, renamed or removed. */
  sync(): void
  setupUri(): string | undefined
  pincode: string
  stop(): Promise<void>
}

/** How long the momentary Pause All switch shows as on before resetting. */
const MOMENTARY_RESET_MS = 1000

/**
 * HAP ships these as ambient const enums, which `verbatimModuleSyntax` can't
 * read at runtime, so the documented values are inlined.
 */
const CATEGORY_BRIDGE = 2
const HAP_SERVICE_COMMUNICATION_FAILURE = -70402

/**
 * Embedded HAP bridge — no Homebridge required.
 *
 * Imported dynamically and only when `SLIPMAT_HOMEKIT=1`, so with the feature
 * off the HAP library is never loaded and nothing is advertised over mDNS.
 */
export async function startHomeKitBridge(deps: HomeKitDeps): Promise<HomeKitBridge> {
  const logger = deps.logger.child({ component: 'homekit' })

  const hap = await import('@homebridge/hap-nodejs')
  const { Accessory, Bridge, Characteristic, Service, uuid } = hap

  const storagePath = join(deps.config.dataDir, 'hap')
  mkdirSync(storagePath, { recursive: true })
  hap.HAPStorage.setCustomStoragePath(storagePath)

  const bridgeName = deps.config.homekit.name
  const bridge = new Bridge(bridgeName, uuid.generate(`slipmat:bridge:${bridgeName}`))

  /** Accessories currently published, keyed by the preset they represent. */
  const presetAccessories = new Map<string, InstanceType<typeof Accessory>>()

  const buildPresetAccessory = (presetId: string, name: string) => {
    const accessory = new Accessory(name, uuid.generate(`slipmat:preset:${presetId}`))
    const service = accessory.addService(Service.Switch, name)

    service
      .getCharacteristic(Characteristic.On)
      // Read straight from the same computation the UI uses, so the switch can
      // never disagree with the app about whether a preset is playing.
      .onGet(() => deps.engine.isStillPlaying(presetId))
      .onSet(async (value) => {
        const preset = deps.repo.get(presetId)
        if (!preset) return
        try {
          if (value) {
            await deps.engine.activate(preset, { trigger: 'homekit' })
          } else {
            await deps.engine.stop(presetId)
          }
        } catch (err) {
          logger.warn({ err, presetId, value }, 'homekit switch failed')
          // Surfaces in the Home app as "No Response" rather than silently lying.
          throw new hap.HapStatusError(HAP_SERVICE_COMMUNICATION_FAILURE)
        }
      })

    return accessory
  }

  const pauseAllAccessory = new Accessory('Pause All Music', uuid.generate('slipmat:pause-all'))
  const pauseAllService = pauseAllAccessory.addService(Service.Switch, 'Pause All Music')
  pauseAllService
    .getCharacteristic(Characteristic.On)
    // Momentary: "is all music paused" isn't a meaningful persistent state, so
    // it always reads off and springs back after being switched on.
    .onGet(() => false)
    .onSet(async (value) => {
      if (!value) return
      logger.info('homekit pause-all switch set')
      await pauseAllMusic({
        driver: deps.driver,
        store: deps.store,
        engine: deps.engine,
        logger,
      })
      setTimeout(() => {
        pauseAllService.updateCharacteristic(Characteristic.On, false)
      }, MOMENTARY_RESET_MS).unref()
    })
  bridge.addBridgedAccessory(pauseAllAccessory)

  const muteAllAccessory = new Accessory('Mute All', uuid.generate('slipmat:mute-all'))
  const muteAllService = muteAllAccessory.addService(Service.Switch, 'Mute All')
  muteAllService
    .getCharacteristic(Characteristic.On)
    // Stateful, unlike Pause All: "is every room muted" is a real answer, and
    // it stays true to rooms muted or unmuted one at a time.
    .onGet(() => isEverythingMuted(deps.store.current))
    .onSet(async (value) => {
      logger.info({ muted: !!value }, 'homekit mute-all switch set')
      const result = await muteAll({ driver: deps.driver, store: deps.store, logger }, !!value)
      if (result.changedZoneIds.length === 0 && result.failedZoneIds.length > 0) {
        throw new hap.HapStatusError(HAP_SERVICE_COMMUNICATION_FAILURE)
      }
    })
  bridge.addBridgedAccessory(muteAllAccessory)

  /** Per-room mute switches, keyed by zone id. */
  const muteAccessories = new Map<string, InstanceType<typeof Accessory>>()

  const muteSwitchName = (zoneName: string) => `${zoneName} Mute`

  const buildMuteAccessory = (zoneId: string, zoneName: string) => {
    const name = muteSwitchName(zoneName)
    // Keyed by the zone's device id, which survives restarts and room renames.
    const accessory = new Accessory(name, uuid.generate(`slipmat:mute:${zoneId}`))
    const service = accessory.addService(Service.Switch, name)

    const reachableZone = () => {
      const zone = deps.store.current.zones.find((candidate) => candidate.id === zoneId)
      // Kept rather than removed while the room is offline — removing an
      // accessory silently breaks every automation that uses it.
      if (!zone || zone.unreachable) {
        throw new hap.HapStatusError(HAP_SERVICE_COMMUNICATION_FAILURE)
      }
      return zone
    }

    service
      .getCharacteristic(Characteristic.On)
      .onGet(() => reachableZone().muted)
      .onSet(async (value) => {
        reachableZone()
        try {
          await deps.driver.setMute(zoneId, !!value)
          deps.store.refresh()
        } catch (err) {
          logger.warn({ err, zoneId, value }, 'homekit mute switch failed')
          throw new hap.HapStatusError(HAP_SERVICE_COMMUNICATION_FAILURE)
        }
      })

    return accessory
  }

  const syncMuteSwitches = () => {
    const wanted = deps.settings.homekitMuteZones()
    const wantedIds = new Set(wanted.map((zone) => zone.zoneId))

    for (const [zoneId, accessory] of muteAccessories) {
      if (wantedIds.has(zoneId)) continue
      bridge.removeBridgedAccessory(accessory, false)
      muteAccessories.delete(zoneId)
    }

    for (const { zoneId, zoneName } of wanted) {
      // Prefer the live name; the stored one only covers a room that's offline.
      const liveName = deps.store.current.zones.find((zone) => zone.id === zoneId)?.name ?? zoneName
      const existing = muteAccessories.get(zoneId)
      if (existing) {
        existing
          .getService(Service.Switch)
          ?.updateCharacteristic(Characteristic.Name, muteSwitchName(liveName))
        continue
      }
      const accessory = buildMuteAccessory(zoneId, liveName)
      muteAccessories.set(zoneId, accessory)
      bridge.addBridgedAccessory(accessory)
    }
  }

  /** Per-room volume dimmers, keyed by zone id. */
  const volumeDimmers = new Map<string, VolumeDimmer>()

  const syncVolumeDimmers = () => {
    const wanted = deps.settings.homekitVolumeZones()
    const wantedIds = new Set(wanted.map((zone) => zone.zoneId))

    for (const [zoneId, dimmer] of volumeDimmers) {
      if (wantedIds.has(zoneId)) continue
      bridge.removeBridgedAccessory(dimmer.accessory, false)
      volumeDimmers.delete(zoneId)
    }

    for (const { zoneId, zoneName } of wanted) {
      if (volumeDimmers.has(zoneId)) continue
      // Prefer the live name; the stored one only covers a room that's offline.
      const liveName = deps.store.current.zones.find((zone) => zone.id === zoneId)?.name ?? zoneName
      const dimmer = buildVolumeDimmer({
        hap,
        zoneId,
        zoneName: liveName,
        driver: deps.driver,
        store: deps.store,
        logger,
      })
      volumeDimmers.set(zoneId, dimmer)
      bridge.addBridgedAccessory(dimmer.accessory)
    }
  }

  const sync = () => {
    const wanted = deps.repo.list().filter((preset) => preset.homekitEnabled)
    const wantedIds = new Set(wanted.map((preset) => preset.id))

    for (const [presetId, accessory] of presetAccessories) {
      if (wantedIds.has(presetId)) continue
      bridge.removeBridgedAccessory(accessory, false)
      presetAccessories.delete(presetId)
    }

    for (const preset of wanted) {
      const existing = presetAccessories.get(preset.id)
      if (existing) {
        // A rename should follow through to the Home app.
        existing.getService(Service.Switch)?.updateCharacteristic(Characteristic.Name, preset.name)
        continue
      }
      const accessory = buildPresetAccessory(preset.id, preset.name)
      presetAccessories.set(preset.id, accessory)
      bridge.addBridgedAccessory(accessory)
    }

    syncMuteSwitches()
    syncVolumeDimmers()

    logger.info(
      {
        presetSwitches: presetAccessories.size,
        muteSwitches: muteAccessories.size,
        volumeDimmers: volumeDimmers.size,
      },
      'homekit accessories synced',
    )
  }

  sync()

  bridge.publish({
    username: deriveUsername(bridgeName),
    pincode: deps.pincode,
    port: 0,
    category: CATEGORY_BRIDGE,
    addIdentifyingMaterial: true,
  })

  // Push state changes so the Home app updates without being opened and polled.
  deps.store.on('change', () => {
    for (const [presetId, accessory] of presetAccessories) {
      accessory
        .getService(Service.Switch)
        ?.updateCharacteristic(Characteristic.On, deps.engine.isStillPlaying(presetId))
    }
    muteAllService.updateCharacteristic(Characteristic.On, isEverythingMuted(deps.store.current))
    for (const [zoneId, accessory] of muteAccessories) {
      const zone = deps.store.current.zones.find((candidate) => candidate.id === zoneId)
      const service = accessory.getService(Service.Switch)
      if (!zone || !service) continue
      service.updateCharacteristic(Characteristic.On, zone.muted)
      const name = muteSwitchName(zone.name)
      if (service.getCharacteristic(Characteristic.Name).value !== name) {
        service.updateCharacteristic(Characteristic.Name, name)
      }
    }
    for (const dimmer of volumeDimmers.values()) dimmer.push()
  })

  // Not the PIN: it is shown in Settings, and logs travel further than that.
  logger.info('homekit bridge published')

  return {
    sync,
    setupUri: () => bridge.setupURI(),
    pincode: deps.pincode,
    stop: async () => {
      bridge.unpublish()
    },
  }
}

/**
 * HAP identifies a bridge by a MAC-shaped username. It must be stable across
 * restarts — a new one looks like a different bridge and forces re-pairing —
 * so it's derived from the bridge name rather than generated.
 */
function deriveUsername(seed: string): string {
  let hash = 0
  for (let index = 0; index < seed.length; index++) {
    hash = (Math.imul(31, hash) + seed.charCodeAt(index)) | 0
  }
  const bytes = [0x0e, 0x00, 0x00, 0x00, 0x00, 0x00]
  for (let index = 1; index < 6; index++) {
    bytes[index] = (hash >>> ((index - 1) * 6)) & 0xff
  }
  return bytes.map((byte) => byte.toString(16).padStart(2, '0').toUpperCase()).join(':')
}
