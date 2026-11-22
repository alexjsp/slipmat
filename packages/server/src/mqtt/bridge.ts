import { randomBytes } from 'node:crypto'
import type { MqttConfig } from '../config.js'
import type { Logger } from '../logger.js'
import type { ActivationEngine } from '../presets/activate.js'
import { isEverythingMuted, muteAll } from '../presets/mute-all.js'
import { pauseAllMusic } from '../presets/pause-all.js'
import type { PresetRepository } from '../presets/repository.js'
import type { SonosDriver } from '../sonos/driver.js'
import type { SystemStateStore } from '../state/store.js'
import { connectWithMqttJs, type MqttClientLike, type MqttConnect } from './client.js'

export type MqttDeps = {
  config: MqttConfig
  logger: Logger
  repo: PresetRepository
  engine: ActivationEngine
  driver: SonosDriver
  store: SystemStateStore
  version: string
  /** Injected by tests, which use an in-memory broker. */
  connect?: MqttConnect
}

export type MqttPublisher = {
  /** Re-publish discovery after presets are added, renamed or removed. */
  sync(): void
  connected(): boolean
  stop(): Promise<void>
}

const ON = 'ON'
const OFF = 'OFF'
const ONLINE = 'online'
const OFFLINE = 'offline'

const RECONNECT_MIN_MS = 1000
const RECONNECT_MAX_MS = 60_000

/**
 * A preset's active state is computed rather than stored, and can change
 * without the household state changing (an activation being recorded after
 * its last speaker event). HomeKit reads it on demand; here a slow re-check
 * catches anything the change events missed. Only differences are sent.
 */
const RESYNC_MS = 15_000

/** Entity names Home Assistant shows, after the device name. */
const muteSwitchName = (zoneName: string) => `${zoneName} Mute`

type Entity = {
  component: 'switch' | 'button'
  objectId: string
  config: Record<string, unknown>
}

/**
 * Publishes presets, Pause All, Mute All and a mute switch per room to an
 * MQTT broker, with Home Assistant discovery so they appear without any YAML.
 *
 * Imported dynamically and only when `SLIPMAT_MQTT_URL` is set. Starting never
 * waits on the broker: a broker that's down is retried in the background with
 * a backoff, and the rest of the app carries on regardless.
 *
 * The broker's retained discovery messages double as memory of what was
 * published before. That is how a preset deleted while Slipmat was stopped
 * still gets its entity removed, and how a room that's offline at startup —
 * and so missing from the household entirely — keeps its entity, marked
 * unavailable, instead of vanishing and breaking automations that use it.
 */
export async function startMqttPublisher(deps: MqttDeps): Promise<MqttPublisher> {
  const logger = deps.logger.child({ component: 'mqtt' })
  const { baseTopic: base, discoveryPrefix: prefix } = deps.config
  // Also the device identifier and unique_id prefix, so two instances on one
  // broker stay apart as long as their base topics differ.
  const nodeId = topicSafe(base)

  const topics = {
    status: `${base}/status`,
    presetState: (id: string) => `${base}/preset/${id}/state`,
    presetSet: (id: string) => `${base}/preset/${id}/set`,
    pauseAll: `${base}/pause_all/press`,
    muteAllState: `${base}/mute_all/state`,
    muteAllSet: `${base}/mute_all/set`,
    zoneAvailability: (id: string) => `${base}/zone/${id}/availability`,
    zoneMuteState: (id: string) => `${base}/zone/${id}/mute/state`,
    zoneMuteSet: (id: string) => `${base}/zone/${id}/mute/set`,
    discovery: (component: string, objectId: string) =>
      `${prefix}/${component}/${nodeId}/${objectId}/config`,
  }

  /** Command topics with an id in them, to read the id back out. */
  const patterns = {
    presetSet: new RegExp(`^${escapeRegExp(base)}/preset/([^/]+)/set$`),
    zoneMuteSet: new RegExp(`^${escapeRegExp(base)}/zone/([^/]+)/mute/set$`),
  }

  const device = {
    identifiers: [nodeId],
    name: 'Slipmat',
    manufacturer: 'Slipmat',
    model: 'Sonos control',
    sw_version: deps.version,
  }
  const origin = { name: 'Slipmat', sw_version: deps.version }
  const availability = { availability_topic: topics.status }

  /**
   * Rooms that have an entity, by zone id, with the last name seen. Seeded from
   * the live household and from retained discovery, and never pruned just for
   * being absent — an unplugged speaker drops out of the Sonos topology
   * altogether, which looks exactly like a room that was removed.
   */
  const knownZones = new Map<string, string>()

  /** What the broker holds from us, by topic, so only changes are sent. */
  const published = new Map<string, string>()

  const presetEntity = (id: string, name: string): Entity => {
    const objectId = `preset_${topicSafe(id)}`
    return {
      component: 'switch',
      objectId,
      config: {
        name,
        unique_id: `${nodeId}_${objectId}`,
        command_topic: topics.presetSet(id),
        state_topic: topics.presetState(id),
        icon: 'mdi:playlist-music',
        ...availability,
        device,
        origin,
      },
    }
  }

  const zoneEntity = (id: string, name: string): Entity => {
    const objectId = `zone_${topicSafe(id)}_mute`
    return {
      component: 'switch',
      objectId,
      config: {
        name: muteSwitchName(name),
        unique_id: `${nodeId}_${objectId}`,
        command_topic: topics.zoneMuteSet(id),
        state_topic: topics.zoneMuteState(id),
        icon: 'mdi:volume-off',
        // Unavailable while Slipmat is offline *or* the room is, rather than
        // showing a mute state nobody can read or change.
        availability: [{ topic: topics.status }, { topic: topics.zoneAvailability(id) }],
        availability_mode: 'all',
        device,
        origin,
      },
    }
  }

  const entities = (): Entity[] => [
    ...deps.repo.list().map((preset) => presetEntity(preset.id, preset.name)),
    {
      component: 'button',
      objectId: 'pause_all',
      config: {
        name: 'Pause All Music',
        unique_id: `${nodeId}_pause_all`,
        command_topic: topics.pauseAll,
        payload_press: 'PRESS',
        icon: 'mdi:pause',
        ...availability,
        device,
        origin,
      },
    },
    {
      component: 'switch',
      objectId: 'mute_all',
      config: {
        name: 'Mute All',
        unique_id: `${nodeId}_mute_all`,
        command_topic: topics.muteAllSet,
        state_topic: topics.muteAllState,
        icon: 'mdi:volume-mute',
        ...availability,
        device,
        origin,
      },
    },
    ...[...knownZones].map(([id, name]) => zoneEntity(id, name)),
  ]

  const discoveryTopics = () =>
    new Set(entities().map((entity) => topics.discovery(entity.component, entity.objectId)))

  let client: MqttClientLike | undefined
  let stopped = false
  let reconnectAttempt = 0
  let reconnectTimer: NodeJS.Timeout | undefined
  /** Quiet after the first failure, so a broker down for hours isn't a log line a second. */
  let outageLogged = false

  const send = (topic: string, payload: string) => {
    if (!client?.connected) return
    if (published.get(topic) === payload) return
    client.publish(topic, payload, { retain: true })
    if (payload === '') published.delete(topic)
    else published.set(topic, payload)
  }

  const learnLiveZones = () => {
    for (const zone of deps.store.current.zones) knownZones.set(zone.id, zone.name)
  }

  /** State and availability topics sent so far, to clear the ones no longer wanted. */
  const stateTopics = new Set<string>()
  /** Each room's mute state when last seen, kept up while it's offline. */
  const lastMute = new Map<string, string>()

  const publishStates = () => {
    if (!client?.connected) return
    const wanted = new Map<string, string>()
    for (const preset of deps.repo.list()) {
      wanted.set(topics.presetState(preset.id), deps.engine.isStillPlaying(preset.id) ? ON : OFF)
    }
    wanted.set(topics.muteAllState, isEverythingMuted(deps.store.current) ? ON : OFF)

    const live = new Map(deps.store.current.zones.map((zone) => [zone.id, zone]))
    for (const zoneId of knownZones.keys()) {
      const zone = live.get(zoneId)
      if (!zone || zone.unreachable) {
        // The last mute state is left in place: it is what the room was, and
        // the entity reads unavailable until it is back.
        wanted.set(topics.zoneAvailability(zoneId), OFFLINE)
        const last = lastMute.get(zoneId)
        if (last) wanted.set(topics.zoneMuteState(zoneId), last)
        continue
      }
      lastMute.set(zoneId, zone.muted ? ON : OFF)
      wanted.set(topics.zoneAvailability(zoneId), ONLINE)
      wanted.set(topics.zoneMuteState(zoneId), zone.muted ? ON : OFF)
    }

    // A deleted preset or a forgotten room shouldn't leave its state behind.
    for (const topic of stateTopics) {
      if (wanted.has(topic)) continue
      send(topic, '')
      stateTopics.delete(topic)
    }
    for (const [topic, payload] of wanted) {
      send(topic, payload)
      stateTopics.add(topic)
    }
  }

  const sync = () => {
    if (!client?.connected) return
    learnLiveZones()
    const wanted = entities()
    const wantedTopics = new Set(
      wanted.map((entity) => topics.discovery(entity.component, entity.objectId)),
    )

    // A deleted preset: an empty retained config is how discovery removes it.
    for (const topic of [...published.keys()]) {
      if (topic.endsWith('/config') && !wantedTopics.has(topic)) {
        send(topic, '')
        logger.info({ topic }, 'mqtt entity removed')
      }
    }

    // Unchanged configs aren't resent; a renamed preset or room is, which is
    // how its name follows through to Home Assistant.
    for (const entity of wanted) {
      send(topics.discovery(entity.component, entity.objectId), JSON.stringify(entity.config))
    }

    publishStates()
  }

  /** Everything again, as if for the first time: after a reconnect, or HA restarting. */
  const republish = () => {
    published.clear()
    if (!client?.connected) return
    client.publish(topics.status, ONLINE, { retain: true })
    sync()
  }

  /**
   * A discovery config under our node id, retained or freshly published.
   * Mostly our own, echoed back; the interesting ones are left over from an
   * earlier run, or cleared by someone deleting the device in Home Assistant.
   */
  const onDiscoveryConfig = (topic: string, payload: string) => {
    const wanted = discoveryTopics()

    if (payload === '') {
      if (wanted.has(topic) && published.has(topic)) {
        // Cleared from outside — deleting the device in Home Assistant does
        // this. Rooms that aren't here right now go with it, which is the way
        // to tidy away one that's gone for good; everything current comes back.
        published.delete(topic)
        const zoneId = zoneIdFromTopic(topic)
        if (zoneId && !deps.store.current.zones.some((zone) => zone.id === zoneId)) {
          knownZones.delete(zoneId)
          lastMute.delete(zoneId)
        }
        scheduleSync()
      }
      return
    }
    if (wanted.has(topic)) return

    // A room from an earlier run that isn't in the household right now: keep
    // its entity, unavailable, until it comes back.
    const zone = zoneFromConfig(payload)
    if (zone && topic === topics.discovery('switch', `zone_${topicSafe(zone.id)}_mute`)) {
      if (!knownZones.has(zone.id)) knownZones.set(zone.id, zone.name)
      published.set(topic, payload)
      scheduleSync()
      return
    }

    // A preset deleted while we weren't connected, or something we no longer
    // publish. Its retained state goes with it.
    client?.publish(topic, '', { retain: true })
    const stateTopic = stateTopicFromConfig(payload)
    if (stateTopic) client?.publish(stateTopic, '', { retain: true })
    logger.info({ topic }, 'mqtt stale entity removed')
  }

  const zoneIdFromTopic = (topic: string) => {
    for (const [zoneId] of knownZones) {
      if (topic === topics.discovery('switch', `zone_${topicSafe(zoneId)}_mute`)) return zoneId
    }
    return undefined
  }

  const stateTopicFromConfig = (payload: string): string | undefined => {
    try {
      const { state_topic: topic } = JSON.parse(payload) as { state_topic?: unknown }
      // Only ever one of ours: a config is just data, and could name anything.
      return typeof topic === 'string' && topic.startsWith(`${base}/`) && !/[+#]/.test(topic)
        ? topic
        : undefined
    } catch {
      return undefined
    }
  }

  const zoneFromConfig = (payload: string): { id: string; name: string } | undefined => {
    try {
      const config = JSON.parse(payload) as { name?: unknown; command_topic?: unknown }
      const id =
        typeof config.command_topic === 'string'
          ? capture(patterns.zoneMuteSet, config.command_topic)
          : undefined
      if (!id) return undefined
      const name = typeof config.name === 'string' ? config.name.replace(/ Mute$/, '') : id
      return { id, name }
    } catch {
      return undefined
    }
  }

  let syncScheduled = false
  /** Coalesces a burst of retained messages into one pass. */
  const scheduleSync = () => {
    if (syncScheduled) return
    syncScheduled = true
    setImmediate(() => {
      syncScheduled = false
      sync()
    })
  }

  const onCommand = async (topic: string, payload: string) => {
    const value = payload.trim().toUpperCase()

    if (topic === topics.pauseAll) {
      logger.info('mqtt pause-all pressed')
      await pauseAllMusic({ driver: deps.driver, store: deps.store, engine: deps.engine, logger })
      return
    }

    if (topic === topics.muteAllSet) {
      if (value !== ON && value !== OFF) return
      logger.info({ muted: value === ON }, 'mqtt mute-all set')
      await muteAll({ driver: deps.driver, store: deps.store, logger }, value === ON)
      return
    }

    const presetId = capture(patterns.presetSet, topic)
    if (presetId) {
      const found = deps.repo.get(presetId)
      if (!found || (value !== ON && value !== OFF)) return
      // The same calls as the HomeKit switch, so a repeated "on" is the
      // activation engine's no-op rather than a reshuffle.
      if (value === ON) await deps.engine.activate(found, { trigger: 'mqtt' })
      else await deps.engine.stop(presetId)
      return
    }

    const zoneId = capture(patterns.zoneMuteSet, topic)
    if (zoneId) {
      if (value !== ON && value !== OFF) return
      const live = deps.store.current.zones.find((candidate) => candidate.id === zoneId)
      if (!live || live.unreachable) {
        logger.warn({ zoneId }, 'mqtt mute ignored: room is offline')
        return
      }
      await deps.driver.setMute(zoneId, value === ON)
      deps.store.refresh()
    }
  }

  const onMessage = (topic: string, payload: string, retained: boolean) => {
    if (topic === `${prefix}/status`) {
      // Home Assistant announcing it has (re)started: it has forgotten
      // nothing retained, but republishing is what its docs ask for. The
      // retained copy arrives on every subscribe and needs no answer.
      if (payload === ONLINE && !retained) republish()
      return
    }
    if (topic.startsWith(`${prefix}/`)) {
      onDiscoveryConfig(topic, payload)
      return
    }
    if (retained) {
      // A command someone published with retain set would otherwise replay on
      // every reconnect — restarting a preset each time the broker blips.
      logger.warn({ topic }, 'mqtt ignored a retained command')
      return
    }
    onCommand(topic, payload)
      .catch((err) => logger.warn({ err, topic, payload }, 'mqtt command failed'))
      .finally(() => publishStates())
  }

  const scheduleReconnect = () => {
    if (stopped || reconnectTimer) return
    const delay = Math.min(RECONNECT_MIN_MS * 2 ** reconnectAttempt, RECONNECT_MAX_MS)
    reconnectAttempt += 1
    reconnectTimer = setTimeout(() => {
      reconnectTimer = undefined
      if (!stopped) client?.reconnect()
    }, delay)
    reconnectTimer.unref()
  }

  const connect = deps.connect ?? connectWithMqttJs
  client = await connect({
    url: deps.config.url,
    username: deps.config.username,
    password: deps.config.password,
    clientId: `${nodeId}-${randomBytes(4).toString('hex')}`,
    will: { topic: topics.status, payload: OFFLINE },
  })

  client.onConnect(() => {
    reconnectAttempt = 0
    outageLogged = false
    // The URL has had its credentials taken out by config, so it's safe here.
    logger.info({ broker: deps.config.url }, 'mqtt connected')
    client?.subscribe([
      topics.presetSet('+'),
      topics.pauseAll,
      topics.muteAllSet,
      topics.zoneMuteSet('+'),
      `${prefix}/status`,
      `${prefix}/+/${nodeId}/+/config`,
    ])
    republish()
  })

  client.onClose(() => {
    if (stopped) return
    if (!outageLogged) {
      outageLogged = true
      logger.warn(
        { broker: deps.config.url },
        'mqtt broker unreachable; retrying in the background',
      )
    }
    scheduleReconnect()
  })

  client.onError((err) => {
    // Every failed attempt raises one of these as well as a close; the close
    // handler has already said the broker is unreachable.
    logger.debug({ err: err.message }, 'mqtt connection error')
  })

  client.onMessage(onMessage)

  const onStoreChange = () => sync()
  deps.store.on('change', onStoreChange)
  const resync = setInterval(publishStates, RESYNC_MS)
  resync.unref()

  return {
    sync,
    connected: () => !!client?.connected,
    stop: async () => {
      stopped = true
      clearInterval(resync)
      if (reconnectTimer) clearTimeout(reconnectTimer)
      deps.store.off('change', onStoreChange)
      // A clean disconnect doesn't fire the will, so say it ourselves.
      if (client?.connected) client.publish(topics.status, OFFLINE, { retain: true })
      await client?.end()
    },
  }
}

/** Ids end up as topic levels and in unique_ids, where only a plain set is safe. */
function topicSafe(value: string): string {
  return value.replace(/[^A-Za-z0-9_-]/g, '_')
}

function capture(pattern: RegExp, value: string): string | undefined {
  return pattern.exec(value)?.[1]
}

function escapeRegExp(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
}
