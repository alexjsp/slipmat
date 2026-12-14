import { existsSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import fastifyStatic from '@fastify/static'
import fastifyWebsocket from '@fastify/websocket'
import {
  type HomeKitZone,
  homekitZoneSelectionRequestSchema,
  publicAccessInputSchema,
} from '@slipmat/shared'
import Fastify, { type FastifyBaseLogger, type FastifyInstance } from 'fastify'
import { ZodError } from 'zod'
import { registerAuth } from './auth.js'
import type { Config } from './config.js'
import { openDatabase } from './db/index.js'
import { DeviceStore } from './devices.js'
import { buildGuestServer } from './guest-server.js'
import type { HomeKitBridge } from './homekit/bridge.js'
import type { Logger } from './logger.js'
import type { MqttPublisher } from './mqtt/bridge.js'
import type { MqttConnect } from './mqtt/client.js'
import { PartyEngine } from './party/engine.js'
import { ITunesCatalog } from './party/itunes.js'
import { ActivationEngine } from './presets/activate.js'
import { PresetRepository } from './presets/repository.js'
import { PublicAccessMonitor, type TailscaleStatus, tailscaleOverSocket } from './public-access.js'
import { registerPartyRoutes } from './routes/party.js'
import { registerPlaybackRoutes } from './routes/playback.js'
import { registerPresetRoutes } from './routes/presets.js'
import { registerSourceRoutes } from './routes/sources.js'
import { registerSyncRoutes } from './routes/sync.js'
import { registerSystemRoutes } from './routes/system.js'
import { registerTriggerRoutes } from './routes/triggers.js'
import { registerWebhookRoutes } from './routes/webhooks.js'
import { SettingsStore } from './settings.js'
import { AppleMusicAccount } from './sonos/apple-music.js'
import { ArtCache } from './sonos/art-cache.js'
import { createDriver } from './sonos/create-driver.js'
import type { SonosDriver } from './sonos/driver.js'
import { SourceCache } from './sources/cache.js'
import { SourceRefresher } from './sources/refresher.js'
import { SourceResolver } from './sources/resolver.js'
import { SystemStateStore } from './state/store.js'
import { ChangeCounter } from './sync/changes.js'
import { TriggerRepository } from './triggers/repository.js'
import { Scheduler } from './triggers/scheduler.js'

export type BuildServerOptions = {
  config: Config
  logger: Logger
  /** Injected by tests so nothing ever reaches a real household. */
  driver?: SonosDriver
  /** Injected by tests so MQTT goes to an in-memory broker. */
  mqttConnect?: MqttConnect
  /** Injected by tests so party search never reaches Apple. */
  catalog?: ITunesCatalog
  /** Injected by tests in place of asking a real tailscaled. */
  tailscale?: () => Promise<TailscaleStatus | null>
  /** Injected by tests for the public address's reachability check. */
  fetch?: typeof fetch
}

export type App = FastifyInstance

/**
 * What runs alongside the main app: the guest-only server for the guest port,
 * and what watches the public address, which is started once both are
 * listening so its first check can find the guest port.
 *
 * Kept off the app itself: a Fastify instance is thenable, so an async
 * function returning one hands back what it resolves to, extras or not.
 */
export type Companions = { guest: FastifyInstance; publicAccess: PublicAccessMonitor }
const companions = new WeakMap<App, Companions>()

export function companionsOf(app: App): Companions {
  const found = companions.get(app)
  if (!found) throw new Error('Not an app made by buildServer')
  return found
}

export async function buildServer({
  config,
  logger,
  driver: injected,
  mqttConnect,
  catalog,
  tailscale,
  fetch: fetchImpl,
}: BuildServerOptions): Promise<App> {
  // Widened to FastifyBaseLogger deliberately: passing pino's concrete Logger
  // specialises Fastify's logger generic, which then makes every route module
  // typed against a plain FastifyInstance incompatible.
  const app = Fastify({
    loggerInstance: logger as FastifyBaseLogger,
    // Forwarded headers are believed only from a proxy on this machine or the
    // LAN. `true` believed them from anyone, so any client could name its own
    // address and walk straight past the login throttle.
    trustProxy: 'loopback, linklocal, uniquelocal',
  })

  const driver = injected ?? createDriver(config, logger)
  await driver.start()

  const store = new SystemStateStore(driver)

  app.addHook('onClose', async () => {
    store.close()
    await driver.stop()
  })

  await app.register(fastifyWebsocket)

  const db =
    config.fakeSonos && config.dataDir === ':memory:'
      ? openDatabase({ inMemory: true })
      : openDatabase({ dataDir: config.dataDir })
  // One counter for presets and the blocklist alike, so a paired device's
  // cursor covers both.
  const changes = new ChangeCounter(db)
  const settings = new SettingsStore(db, changes)

  // Registered before any route so the Host check and session guard see
  // everything, including the WebSocket upgrade.
  const auth = await registerAuth(app, { config, logger, settings, devices: new DeviceStore(db) })

  app.get('/api/health', async () => ({
    status: 'ok',
    version: process.env.SLIPMAT_VERSION ?? 'dev',
    sonosReady: store.current.ready,
  }))

  await registerSystemRoutes(app, { store, changes })
  // Kept on disk beside the database: the speaker is slow to find art, so
  // each piece is only ever asked of it once.
  const art = new ArtCache(driver, {
    dir: config.dataDir === ':memory:' ? undefined : join(config.dataDir, 'art'),
  })
  // Art asked for while a party's on may be a library song Apple has a copy of.
  let wantArt = (_path: string) => {}
  const artForPages = {
    get: (zoneId: string, path: string) => {
      wantArt(path)
      return art.get(zoneId, path)
    },
  }
  let partyShowsArt = (_zone: string, _path: string) => false
  await registerPlaybackRoutes(app, {
    driver,
    store,
    art: artForPages,
    mayShowArt: (request, zone, path) => auth.isSignedIn(request) || partyShowsArt(zone, path),
  })

  const appleMusic = new AppleMusicAccount({ driver, settings })
  appleMusic.start()
  app.addHook('onClose', async () => appleMusic.stop())

  const resolver = new SourceResolver({
    driver,
    logger,
    appleMusic,
    utilityZoneId: config.utilityZoneId,
    allowScratchQueueExpansion: config.allowQueueExpansion,
  })
  await registerSourceRoutes(app, { driver, resolver })

  const cache = new SourceCache(db, resolver, logger)
  const repo = new PresetRepository(db, changes)
  // A function, not a value: the zone is a stored setting, and a scheduler that
  // captured it at boot would keep firing on the old one until a restart.
  const timeZone = () => settings.timeZone(config.timeZone)
  // One party at a time, started by playing a preset with party mode on.
  const partyCatalog = catalog ?? new ITunesCatalog({ country: config.storefront })
  const party = new PartyEngine({
    driver,
    catalog: partyCatalog,
    store,
    settings,
    blocklist: () => settings.blocklist(),
    logger,
  })
  party.start()
  app.addHook('onClose', async () => party.stop())
  // Guests scroll through what's coming up; have its art ready before they do.
  party.on('change', () => art.warm(party.artComingUp()))
  wantArt = (path) => party.artWanted(path)
  partyShowsArt = (zone, path) => party.showsArt(zone, path)

  const engine = new ActivationEngine({
    db,
    driver,
    store,
    cache,
    logger,
    repo,
    timeZone,
    settings,
    listener: {
      replacing: (_presetId, zoneIds) => party.replacing(zoneIds),
      queueStarted: (preset, coordinatorZoneId) => party.begin(preset, coordinatorZoneId),
      queueFilled: (presetId) => party.queueFilled(presetId),
    },
  })
  const publicAccess = new PublicAccessMonitor({
    settings,
    configuredUrl: config.publicUrl,
    guestPort: config.guestPort,
    logger,
    tailscale: tailscale ?? tailscaleOverSocket(config.tailscaleSocket),
    fetch: fetchImpl,
    // Invites show the public address, so whoever's watching needs the new one.
    onUrlChange: () => party.republish(),
  })
  app.addHook('onClose', async () => publicAccess.stop())
  const publicUrl = () => publicAccess.url()
  await registerPartyRoutes(app, {
    mode: 'home',
    party,
    catalog: partyCatalog,
    isHost: auth.isSignedIn,
    logger,
    publicUrl,
  })

  app.get('/api/public-access', async () => publicAccess.state())
  app.put('/api/public-access', async (request) => {
    const { url } = publicAccessInputSchema.parse(request.body)
    publicAccess.setSettingsUrl(url)
    return publicAccess.state()
  })
  app.post('/api/public-access/check', async () => publicAccess.recheck())

  // Reality can drift while we're not looking (someone pauses in the Sonos app,
  // a speaker reboots), so re-derive active state whenever anything changes.
  store.on('change', () => engine.reconcile())

  // Streaming playlists change under us — a weekly mix would otherwise keep
  // serving last week's tracks until something happened to refresh it.
  const refresher = new SourceRefresher({ repo, cache, logger })
  refresher.start()
  app.addHook('onClose', async () => refresher.stop())

  // Off unless SLIPMAT_HOMEKIT=1, and the HAP library is only imported when it
  // is — so with the feature off nothing is advertised over mDNS at all.
  let homekit: HomeKitBridge | undefined
  if (config.homekit.enabled) {
    try {
      const { startHomeKitBridge } = await import('./homekit/bridge.js')
      homekit = await startHomeKitBridge({
        config,
        logger,
        repo,
        engine,
        driver,
        store,
        settings,
        pincode: config.homekit.pin ?? settings.homekitPin(),
      })
      app.addHook('onClose', async () => homekit?.stop())
    } catch (err) {
      // A HomeKit failure must not take the whole app down with it.
      logger.error({ err }, 'HomeKit bridge failed to start; continuing without it')
    }
  }

  // Off unless SLIPMAT_MQTT_URL is set, and the client library is likewise only
  // imported when it is. Never waits on the broker: one that's down is retried
  // in the background.
  let mqtt: MqttPublisher | undefined
  if (config.mqtt) {
    try {
      const { startMqttPublisher } = await import('./mqtt/bridge.js')
      mqtt = await startMqttPublisher({
        config: config.mqtt,
        logger,
        repo,
        engine,
        driver,
        store,
        version: process.env.SLIPMAT_VERSION ?? 'dev',
        connect: mqttConnect,
      })
      app.addHook('onClose', async () => mqtt?.stop())
    } catch (err) {
      logger.error({ err }, 'MQTT publisher failed to start; continuing without it')
    }
  }

  const onPresetsChanged = () => {
    homekit?.sync()
    mqtt?.sync()
  }
  await registerPresetRoutes(app, { repo, engine, driver, cache, onPresetsChanged, timeZone })
  await registerSyncRoutes(app, { repo, settings, driver, cache, onPresetsChanged })
  await registerWebhookRoutes(app, { repo, engine, driver, store, settings, timeZone })

  const triggers = new TriggerRepository(db)
  const scheduler = new Scheduler({
    triggers,
    presets: repo,
    engine,
    driver,
    store,
    logger,
    timeZone,
  })
  scheduler.start()
  app.addHook('onClose', async () => scheduler.stop())

  await registerTriggerRoutes(app, { triggers, scheduler, timeZone })

  app.get('/api/homekit', async () => ({
    enabled: config.homekit.enabled,
    running: !!homekit,
    pincode: homekit?.pincode ?? null,
    setupUri: homekit?.setupUri() ?? null,
    muteZones: settings.homekitMuteZones(),
    volumeZones: settings.homekitVolumeZones(),
  }))

  /**
   * Turns the rooms picked in Settings into a stored list. Names come from the
   * live state, not the client, and are kept for rooms that are offline right
   * now so their accessories keep a sensible name. Undefined means a room id
   * nobody has ever seen.
   */
  const resolveHomekitZones = (
    zoneIds: string[],
    previous: HomeKitZone[],
  ): { zones: HomeKitZone[] } | { unknownZoneId: string } => {
    const saved = new Map(previous.map((zone) => [zone.zoneId, zone]))
    const live = new Map(store.current.zones.map((zone) => [zone.id, zone]))
    const zones: HomeKitZone[] = []
    for (const zoneId of new Set(zoneIds)) {
      const zoneName = live.get(zoneId)?.name ?? saved.get(zoneId)?.zoneName
      if (!zoneName) return { unknownZoneId: zoneId }
      zones.push({ zoneId, zoneName })
    }
    return { zones }
  }

  /** Which rooms get a HomeKit mute switch. */
  app.put('/api/homekit/mute-zones', async (request, reply) => {
    const body = homekitZoneSelectionRequestSchema.parse(request.body)
    const result = resolveHomekitZones(body.zoneIds, settings.homekitMuteZones())
    if ('unknownZoneId' in result) {
      return reply
        .status(400)
        .send({ error: 'unknown_zone', message: `No room with id ${result.unknownZoneId}` })
    }
    settings.setHomekitMuteZones(result.zones)
    homekit?.sync()
    return { muteZones: result.zones }
  })

  /** Which rooms get a HomeKit volume dimmer. */
  app.put('/api/homekit/volume-zones', async (request, reply) => {
    const body = homekitZoneSelectionRequestSchema.parse(request.body)
    const result = resolveHomekitZones(body.zoneIds, settings.homekitVolumeZones())
    if ('unknownZoneId' in result) {
      return reply
        .status(400)
        .send({ error: 'unknown_zone', message: `No room with id ${result.unknownZoneId}` })
    }
    settings.setHomekitVolumeZones(result.zones)
    homekit?.sync()
    return { volumeZones: result.zones }
  })

  app.get('/api/mqtt', async () => ({
    enabled: !!config.mqtt,
    connected: mqtt?.connected() ?? false,
    // Credentials were taken out of the URL when the config was loaded.
    broker: config.mqtt?.url ?? null,
  }))

  app.setErrorHandler((error, request, reply) => {
    if (error instanceof ZodError) {
      return reply
        .status(400)
        .send({ error: 'bad_request', message: 'Invalid request', details: error.issues })
    }
    request.log.error({ err: error }, 'unhandled error')
    return reply.status(500).send({ error: 'internal_error', message: 'Something went wrong' })
  })

  // The built SPA is copied next to the server bundle in the Docker image. In
  // dev it doesn't exist and Vite serves the UI on its own port instead.
  const webRoot = resolve(dirname(fileURLToPath(import.meta.url)), '../public')
  if (existsSync(join(webRoot, 'index.html'))) {
    await app.register(fastifyStatic, { root: webRoot })
    app.setNotFoundHandler((request, reply) => {
      if (request.url.startsWith('/api/')) {
        return reply.status(404).send({ error: 'not_found', message: 'No such endpoint' })
      }
      return reply.sendFile('index.html')
    })
  } else {
    logger.warn({ webRoot }, 'no built UI found; serving API only')
  }

  const guest = await buildGuestServer({
    party,
    catalog: partyCatalog,
    art: artForPages,
    logger,
    publicUrl,
    instance: publicAccess.instance,
    webRoot,
  })
  app.addHook('onClose', async () => guest.close())

  companions.set(app, { guest, publicAccess })
  return app
}
