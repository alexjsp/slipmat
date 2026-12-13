import { EventEmitter } from 'node:events'
import { MetaDataHelper, SonosDevice, SonosManager } from '@svrooij/sonos'
import type { Track as SonosTrack } from '@svrooij/sonos/lib/models/index.js'
import { PlayMode } from '@svrooij/sonos/lib/models/playmode.js'
import type { ZoneGroup } from '@svrooij/sonos/lib/models/zone-group.js'
import type { AVTransportServiceEvent } from '@svrooij/sonos/lib/services/index.js'
import type { Logger } from '../logger.js'
import type { DidlEntry } from './didl.js'
import { asMetadataDocument, isContainerClass, parseDidl } from './didl.js'
import type {
  DriverBrowseItem,
  DriverBrowseResult,
  DriverEvents,
  DriverGroup,
  DriverMusicService,
  DriverPlayMode,
  DriverSnapshot,
  DriverTrack,
  DriverZone,
  SonosDriver,
} from './driver.js'
import { UnknownZoneError } from './errors.js'
import { encodeTrackUri, encodeXml, soapEnvelope } from './soap.js'
import { formatDuration, parseDuration } from './time.js'

import { classifyPlaybackKind, followUriFor, queueUriFor } from './uris.js'

/** Sonos returns at most this many Browse results regardless of what we ask. */
const QUEUE_PAGE_SIZE = 1000

/**
 * No gap between topology commands, matching `node-sonos-http-api`.
 *
 * Its `groupWithCoordinator` chains the joins with `.then()` and calls
 * `SetAVTransportURI` bare — sequential, nothing between them. The reliability
 * comes from doing one at a time and from skipping any speaker already
 * following the coordinator, not from spacing.
 *
 * Queue commands are a different matter and do get a gap: those make Sonos
 * expand a container, which is real work for the household rather than a
 * bookkeeping change.
 */

/** UPnP subscriptions last ~10 minutes; renew comfortably inside that. */
const SUBSCRIPTION_CHECK_MS = 4 * 60 * 1000
/** Topology is event-driven, but a slow backstop catches missed notifications. */
const TOPOLOGY_REFRESH_MS = 60 * 1000
/** Position isn't evented, so it has to be polled. The UI interpolates between. */
const POSITION_POLL_MS = 5 * 1000
/** How long to wait between discovery attempts while no speaker has answered. */
const DISCOVERY_RETRY_MS = 30 * 1000
/** Grouping is eventually consistent — how long we wait for topology to settle. */
const TOPOLOGY_SETTLE_TIMEOUT_MS = 5000
const PLAY_MODES: Record<DriverPlayMode, PlayMode> = {
  NORMAL: PlayMode.Normal,
  REPEAT_ALL: PlayMode.RepeatAll,
  SHUFFLE: PlayMode.Shuffle,
  SHUFFLE_NOREPEAT: PlayMode.ShuffleNoRepeat,
}

type DeviceState = {
  volume: number
  muted: boolean
  transportState: DriverGroup['transportState']
  transportUri: string | null
  currentTrackUri: string | null
  currentTrack: DriverTrack | null
  positionSeconds: number | null
  positionUpdatedAt: number | null
  queueTrackNumber: number | null
  unreachable: boolean
}

function emptyDeviceState(): DeviceState {
  return {
    volume: 0,
    muted: false,
    transportState: 'STOPPED',
    transportUri: null,
    currentTrackUri: null,
    currentTrack: null,
    positionSeconds: null,
    positionUpdatedAt: null,
    queueTrackNumber: null,
    unreachable: false,
  }
}

export type RealSonosDriverOptions = {
  logger: Logger
  /** Known speaker IP, used when SSDP discovery can't get through. */
  seedIp?: string | undefined
  discoveryTimeoutSeconds?: number
}

export class RealSonosDriver implements SonosDriver {
  private readonly emitter = new EventEmitter()
  private readonly logger: Logger
  private readonly options: RealSonosDriverOptions

  private manager: SonosManager | undefined
  private zoneGroups: ZoneGroup[] = []
  private readonly deviceState = new Map<string, DeviceState>()
  private readonly subscribed = new Set<string>()

  /** The device that last answered a household-wide read; asked first next time. */
  private lastGoodSourceUuid: string | undefined
  /** Devices whose last household-wide read failed; asked only when nothing else answers. */
  private readonly failedSourceUuids = new Set<string>()

  private timers: NodeJS.Timeout[] = []
  private reconnectTimer: NodeJS.Timeout | undefined
  private topologyRefreshQueued = false
  private stopped = false

  constructor(options: RealSonosDriverOptions) {
    this.options = options
    this.logger = options.logger.child({ component: 'sonos' })
  }

  /**
   * Resolves whether or not any speaker answered.
   *
   * Throwing here took the whole process down, and Docker restarted it into the
   * same failure forever: a new install whose discovery was blocked never got
   * as far as showing a UI, and a server that booted faster than the speakers
   * after a power cut sat in a restart loop until someone noticed. Now the API
   * comes up reporting "not ready", which the UI already explains, and
   * discovery keeps trying in the background.
   */
  async start(): Promise<void> {
    if (await this.connect()) return
    this.logger.warn(
      'No Sonos devices found yet; retrying in the background. Check that the container is on host networking, or set SLIPMAT_SEED_IP to a speaker address.',
    )
    this.scheduleReconnect()
  }

  private scheduleReconnect() {
    if (this.stopped) return
    this.reconnectTimer = setTimeout(() => {
      void this.connect().then((connected) => {
        if (connected) this.logger.info('sonos found after retrying')
        else this.scheduleReconnect()
      })
    }, DISCOVERY_RETRY_MS)
    this.reconnectTimer.unref()
  }

  private async connect(): Promise<boolean> {
    const manager = new SonosManager()

    let found = false
    try {
      if (this.options.seedIp) {
        this.logger.info({ seedIp: this.options.seedIp }, 'initialising from seed device')
        found = await manager.InitializeFromDevice(this.options.seedIp)
      } else {
        this.logger.info('initialising via SSDP discovery')
        found = await manager.InitializeWithDiscovery(this.options.discoveryTimeoutSeconds ?? 10)
      }
    } catch (err) {
      // A discovery timeout and an unreachable seed both arrive as errors.
      this.logger.debug({ err }, 'sonos discovery failed')
    }
    if (!found || this.stopped) return false

    this.manager = manager
    for (const device of manager.Devices) this.attach(device)
    manager.OnNewDevice((device) => {
      this.logger.info({ zone: device.Name, uuid: device.Uuid }, 'new device appeared')
      this.attach(device)
      this.queueTopologyRefresh()
    })

    await this.refreshTopology()
    this.startTimers()

    // `groups`, not `zones` — this counts zone *groups*, and calling it zones
    // reads as a discovery failure whenever anything is grouped.
    this.logger.info(
      { groups: this.zoneGroups.length, devices: this.manager?.Devices.length ?? 0 },
      'sonos ready',
    )
    return true
  }

  async stop(): Promise<void> {
    this.stopped = true
    clearTimeout(this.reconnectTimer)
    for (const timer of this.timers) clearInterval(timer)
    this.timers = []
    for (const device of this.manager?.Devices ?? []) {
      try {
        device.CancelEvents()
      } catch (err) {
        this.logger.debug({ err, zone: device.Name }, 'failed to cancel events')
      }
    }
    this.manager?.CancelSubscription()
    this.manager = undefined
    this.emitter.removeAllListeners()
  }

  on<E extends keyof DriverEvents>(event: E, listener: DriverEvents[E]): void {
    this.emitter.on(event, listener)
  }

  off<E extends keyof DriverEvents>(event: E, listener: DriverEvents[E]): void {
    this.emitter.off(event, listener)
  }

  private changed() {
    if (!this.stopped) this.emitter.emit('change')
  }

  // --- wiring -------------------------------------------------------------

  private attach(device: SonosDevice) {
    const uuid = device.Uuid
    if (this.subscribed.has(uuid)) return
    this.subscribed.add(uuid)
    if (!this.deviceState.has(uuid)) this.deviceState.set(uuid, emptyDeviceState())

    // Touching `.Events` is what subscribes to UPnP notifications.
    const events = device.Events

    events.on('volume', (volume) => {
      this.patch(uuid, { volume, unreachable: false })
    })
    events.on('muted', (muted) => {
      this.patch(uuid, { muted, unreachable: false })
    })
    events.on('avtransport', (data: AVTransportServiceEvent) => {
      this.applyAvTransport(uuid, data)
    })
    events.on('transportState', (state) => {
      // Group states (GROUP_PLAYING) only reach followers; the coordinator is
      // the one that owns real transport state, so ignore them here.
      if (state === 'PLAYING' || state === 'PAUSED_PLAYBACK' || state === 'STOPPED') {
        this.patch(uuid, { transportState: state, unreachable: false })
      }
    })
    events.on('coordinator', () => this.queueTopologyRefresh())
    events.on('groupname', () => this.queueTopologyRefresh())
    events.on('subscriptionError', (err) => {
      this.logger.warn({ err, zone: device.Name }, 'event subscription error')
      this.patch(uuid, { unreachable: true })
    })

    void this.prime(device)
  }

  /**
   * Read a device's current state once at attach time.
   *
   * Without this everything reads as volume 0 / STOPPED until the speaker
   * happens to send its first event, which can be minutes — long enough for the
   * UI to show a wrong picture and for a preset to make decisions on it.
   * All of these calls are read-only.
   */
  private async prime(device: SonosDevice) {
    const uuid = device.Uuid
    try {
      // Sequential, and not because it is faster — it is not. Every device in
      // the household primes at once, so four concurrent reads each becomes
      // dozens of simultaneous requests at startup, and this system does not
      // reward asking it several things at the same time. Nothing is waiting on
      // this, so it can afford to be polite.
      const volume = await device.RenderingControlService.GetVolume({
        InstanceID: 0,
        Channel: 'Master',
      })
      const mute = await device.RenderingControlService.GetMute({
        InstanceID: 0,
        Channel: 'Master',
      })
      const transport = await device.AVTransportService.GetTransportInfo({ InstanceID: 0 })
      const media = await device.AVTransportService.GetMediaInfo({ InstanceID: 0 })

      const state = transport.CurrentTransportState
      this.patch(uuid, {
        volume: volume.CurrentVolume,
        muted: mute.CurrentMute,
        transportState:
          state === 'PLAYING' || state === 'PAUSED_PLAYBACK' || state === 'TRANSITIONING'
            ? state
            : 'STOPPED',
        transportUri: media.CurrentURI || null,
        unreachable: false,
      })

      // Position and track only make sense while something is loaded.
      if (media.CurrentURI) {
        const position = await device.AVTransportService.GetPositionInfo({ InstanceID: 0 })
        this.patch(uuid, {
          currentTrackUri: position.TrackURI || null,
          currentTrack: this.toDriverTrack(uuid, position.TrackMetaData, position.TrackURI),
          positionSeconds: parseDuration(position.RelTime) ?? 0,
          positionUpdatedAt: Date.now(),
          queueTrackNumber: position.Track > 0 ? position.Track : null,
        })
      }
    } catch (err) {
      this.logger.debug({ err, zone: device.Name }, 'failed to prime device state')
      this.patch(uuid, { unreachable: true })
    }
  }

  private applyAvTransport(uuid: string, data: AVTransportServiceEvent) {
    const patch: Partial<DeviceState> = { unreachable: false }

    if (data.AVTransportURI !== undefined) patch.transportUri = data.AVTransportURI || null
    if (data.CurrentTrackURI !== undefined) patch.currentTrackUri = data.CurrentTrackURI || null
    if (data.CurrentTrack !== undefined) {
      patch.queueTrackNumber = data.CurrentTrack > 0 ? data.CurrentTrack : null
    }
    if (data.TransportState !== undefined) {
      const state = data.TransportState
      if (state === 'PLAYING' || state === 'PAUSED_PLAYBACK' || state === 'STOPPED') {
        patch.transportState = state
      } else if (state === 'TRANSITIONING') {
        patch.transportState = 'TRANSITIONING'
      }
    }
    if (data.CurrentTrackMetaData !== undefined) {
      patch.currentTrack = this.toDriverTrack(uuid, data.CurrentTrackMetaData, data.CurrentTrackURI)

      // Only a *different* track resets the position. Sonos re-sends the
      // current track's metadata on any transport change, pausing included, so
      // resetting whenever metadata arrives sent the seek bar back to 0:00
      // every time playback was paused — and polling stops while paused, so
      // nothing corrected it.
      const previousUri = this.deviceState.get(uuid)?.currentTrackUri ?? null
      const nextUri =
        data.CurrentTrackURI !== undefined ? data.CurrentTrackURI || null : previousUri
      if (nextUri !== previousUri) {
        patch.positionSeconds = 0
        patch.positionUpdatedAt = Date.now()
      }
    }

    this.patch(uuid, patch)
  }

  private patch(uuid: string, patch: Partial<DeviceState>) {
    const current = this.deviceState.get(uuid) ?? emptyDeviceState()
    const next = { ...current, ...patch }
    // Avoid waking every WebSocket client for a no-op notification.
    let dirty = false
    for (const key of Object.keys(patch) as (keyof DeviceState)[]) {
      if (current[key] !== next[key]) dirty = true
    }
    this.deviceState.set(uuid, next)
    if (dirty) this.changed()
  }

  private toDriverTrack(
    uuid: string,
    metadata: SonosTrack | string | undefined,
    fallbackUri: string | undefined,
  ): DriverTrack | null {
    if (!metadata || typeof metadata === 'string') {
      return fallbackUri
        ? {
            uri: fallbackUri,
            title: null,
            artist: null,
            album: null,
            artUrl: null,
            durationSeconds: null,
          }
        : null
    }
    const host = this.hostFor(uuid)
    const art = metadata.AlbumArtUri
    return {
      uri: metadata.TrackUri ?? fallbackUri ?? '',
      title: metadata.Title ?? null,
      artist: metadata.Artist ?? null,
      album: metadata.Album ?? null,
      artUrl: art && host ? new URL(art, `http://${host}:1400`).toString() : null,
      durationSeconds: parseDuration(metadata.Duration),
    }
  }

  // --- topology -----------------------------------------------------------

  private queueTopologyRefresh() {
    if (this.topologyRefreshQueued || this.stopped) return
    this.topologyRefreshQueued = true
    // Grouping changes arrive as a burst of events; refresh once after they settle.
    setTimeout(() => {
      this.topologyRefreshQueued = false
      void this.refreshTopology().catch((err) =>
        this.logger.warn({ err }, 'topology refresh failed'),
      )
    }, 250).unref()
  }

  private async refreshTopology(): Promise<void> {
    if (!this.manager) return
    const groups = await this.fromAnyDevice((device) => device.GetZoneGroupState())
    this.reconcileDevices(groups)
    this.zoneGroups = groups
    // A speaker that rebooted comes back with no subscription of its own.
    for (const d of this.manager?.Devices ?? []) this.attach(d)
    this.changed()
  }

  /**
   * Run a household-wide read against whichever speaker will answer it.
   *
   * Any speaker can describe the whole household, so these reads used to go to
   * `Devices[0]` — and when that one speaker died mid-firmware-update, every
   * topology refresh failed from then on. The last good snapshot was one the
   * dying speaker had taken of itself alone, so the UI showed one room for as
   * long as the process lived. Speakers we last heard from are tried first so a
   * dead one costs a timeout only when nothing better is left.
   */
  private async fromAnyDevice<T>(read: (device: SonosDevice) => Promise<T>): Promise<T> {
    const devices = [...(this.manager?.Devices ?? [])]
    if (devices.length === 0) throw new Error('No Sonos devices available')
    // Failures are tracked apart from `unreachable` on purpose: a live speaker
    // fails these reads too, mid-regroup, and that is no reason to grey it out.
    const rank = (device: SonosDevice) => {
      if (device.Uuid === this.lastGoodSourceUuid) return 0
      if (this.failedSourceUuids.has(device.Uuid)) return 3
      return this.deviceState.get(device.Uuid)?.unreachable ? 2 : 1
    }
    devices.sort((a, b) => rank(a) - rank(b))

    let lastError: unknown
    for (const device of devices) {
      try {
        const result = await read(device)
        this.lastGoodSourceUuid = device.Uuid
        this.failedSourceUuids.delete(device.Uuid)
        return result
      } catch (err) {
        lastError = err
        this.logger.debug({ err, zone: device.Name }, 'household read failed; trying another')
        if (this.lastGoodSourceUuid === device.Uuid) this.lastGoodSourceUuid = undefined
        this.failedSourceUuids.add(device.Uuid)
      }
    }
    throw lastError
  }

  /**
   * Bring the library's device list in line with what the household reports.
   *
   * The library only ever adds devices it hears about from its own topology
   * subscription, which is pinned to whichever speaker answered discovery and
   * dies with it. It also never notices a speaker that came back on a new
   * address — after a reboot DHCP can hand out a different lease, and every
   * command would keep going to the old one.
   */
  private reconcileDevices(groups: ZoneGroup[]) {
    const manager = this.manager
    if (!manager) return
    const devices = manager.Devices

    for (const member of groups.flatMap((g) => g.members)) {
      const index = devices.findIndex((d) => d.Uuid === member.uuid)
      const existing = index === -1 ? undefined : devices[index]
      if (existing && existing.Host === member.host && existing.Port === member.port) continue

      if (existing) {
        this.logger.info(
          { zone: member.name, from: existing.Host, to: member.host },
          'speaker moved address',
        )
        try {
          existing.CancelEvents()
        } catch (err) {
          this.logger.debug({ err, zone: member.name }, 'failed to cancel events')
        }
        this.subscribed.delete(member.uuid)
      } else {
        this.logger.info({ zone: member.name, uuid: member.uuid }, 'new device appeared')
      }

      // A new address deserves a fresh chance at answering household reads.
      this.failedSourceUuids.delete(member.uuid)
      const replacement = new SonosDevice(member.host, member.port, member.uuid, member.name)
      if (index === -1) devices.push(replacement)
      else devices[index] = replacement
    }
  }

  private startTimers() {
    const every = (ms: number, fn: () => void) => {
      const timer = setInterval(fn, ms)
      timer.unref()
      this.timers.push(timer)
    }

    every(SUBSCRIPTION_CHECK_MS, () => {
      this.manager
        ?.CheckAllEventSubscriptions()
        .catch((err) => this.logger.warn({ err }, 'subscription renewal failed'))
    })
    every(TOPOLOGY_REFRESH_MS, () => {
      void this.refreshTopology().catch((err) =>
        this.logger.warn({ err }, 'periodic topology refresh failed'),
      )
    })
    every(POSITION_POLL_MS, () => {
      void this.pollPositions()
    })
  }

  /** Position is the one thing Sonos never pushes, so it has to be polled. */
  private async pollPositions() {
    for (const group of this.zoneGroups) {
      const uuid = group.coordinator.uuid
      const state = this.deviceState.get(uuid)
      if (state?.transportState !== 'PLAYING') continue
      const kind = classifyPlaybackKind(state.transportUri, state.currentTrackUri)
      if (kind !== 'queue') continue

      const device = this.deviceByUuid(uuid)
      if (!device) continue
      try {
        const info = await device.AVTransportService.GetPositionInfo()
        this.patch(uuid, {
          positionSeconds: parseDuration(info.RelTime) ?? 0,
          positionUpdatedAt: Date.now(),
          queueTrackNumber: info.Track > 0 ? info.Track : null,
          unreachable: false,
        })
      } catch (err) {
        this.logger.debug({ err, uuid }, 'position poll failed')
      }
    }
  }

  // --- lookups ------------------------------------------------------------

  private deviceByUuid(uuid: string): SonosDevice | undefined {
    return this.manager?.Devices.find((d) => d.Uuid === uuid)
  }

  private hostFor(uuid: string): string | undefined {
    return this.deviceByUuid(uuid)?.Host
  }

  private requireDevice(zoneId: string): SonosDevice {
    const device = this.deviceByUuid(zoneId)
    if (!device) throw new UnknownZoneError(zoneId)
    return device
  }

  /** The coordinator that actually owns playback for this zone's group. */
  private coordinatorFor(zoneId: string): SonosDevice {
    const group = this.zoneGroups.find(
      (g) => g.coordinator.uuid === zoneId || g.members.some((m) => m.uuid === zoneId),
    )
    const coordinatorUuid = group?.coordinator.uuid ?? zoneId
    return this.requireDevice(coordinatorUuid)
  }

  // --- snapshot -----------------------------------------------------------

  snapshot(): DriverSnapshot {
    const zones: DriverZone[] = []
    const groups: DriverGroup[] = []

    for (const group of this.zoneGroups) {
      // Invisible members are bonded satellites and subs — part of a zone, never
      // a zone of their own.
      const visible = group.members.filter((m) => !m.Invisible)
      const bondedByZone = new Map<string, number>()
      for (const member of group.members) {
        if (member.Invisible) continue
        const bonded = group.members.filter(
          (m) => m.Invisible && m.ChannelMapSet && m.uuid.startsWith(member.uuid.slice(0, 8)),
        ).length
        bondedByZone.set(member.uuid, bonded + 1)
      }

      for (const member of visible) {
        const state = this.deviceState.get(member.uuid) ?? emptyDeviceState()
        zones.push({
          id: member.uuid,
          name: member.name,
          host: member.host,
          port: member.port,
          volume: state.volume,
          muted: state.muted,
          bondedDeviceCount: bondedByZone.get(member.uuid) ?? 1,
          unreachable: state.unreachable,
        })
      }

      const coordinatorState = this.deviceState.get(group.coordinator.uuid) ?? emptyDeviceState()
      // Interpolate between polls so the UI progress bar doesn't stutter.
      const elapsed = coordinatorState.positionUpdatedAt
        ? (Date.now() - coordinatorState.positionUpdatedAt) / 1000
        : 0
      const position =
        coordinatorState.positionSeconds === null
          ? null
          : coordinatorState.transportState === 'PLAYING'
            ? coordinatorState.positionSeconds + elapsed
            : coordinatorState.positionSeconds

      groups.push({
        coordinatorZoneId: group.coordinator.uuid,
        memberZoneIds: visible.map((m) => m.uuid),
        transportState: coordinatorState.transportState,
        transportUri: coordinatorState.transportUri,
        currentTrackUri: coordinatorState.currentTrackUri,
        currentTrack: coordinatorState.currentTrack,
        positionSeconds: position,
        queueTrackNumber: coordinatorState.queueTrackNumber,
        volume: coordinatorState.volume,
        muted: coordinatorState.muted,
      })
    }

    return {
      ready: this.zoneGroups.length > 0,
      householdId: null,
      zones,
      groups,
    }
  }

  // --- commands -----------------------------------------------------------

  async play(zoneId: string): Promise<void> {
    await this.coordinatorFor(zoneId).Play()
  }

  async pause(zoneId: string): Promise<void> {
    await this.coordinatorFor(zoneId).Pause()
  }

  async next(zoneId: string): Promise<void> {
    await this.coordinatorFor(zoneId).Next()
  }

  async previous(zoneId: string): Promise<void> {
    await this.coordinatorFor(zoneId).Previous()
  }

  async seek(zoneId: string, positionSeconds: number): Promise<void> {
    await this.coordinatorFor(zoneId).SeekPosition(formatDuration(positionSeconds))
  }

  async setVolume(zoneId: string, volume: number): Promise<void> {
    await this.requireDevice(zoneId).RenderingControlService.SetVolume({
      InstanceID: 0,
      Channel: 'Master',
      DesiredVolume: volume,
    })
    this.patch(zoneId, { volume })
  }

  async setMute(zoneId: string, muted: boolean): Promise<void> {
    await this.requireDevice(zoneId).RenderingControlService.SetMute({
      InstanceID: 0,
      Channel: 'Master',
      DesiredMute: muted,
    })
    this.patch(zoneId, { muted })
  }

  async joinGroup(
    coordinatorZoneId: string,
    zoneIds: string[],
    options: { settle?: boolean; makeStandalone?: boolean } = {},
  ): Promise<void> {
    // The coordinator must own its own group before anyone can follow it — but
    // not if it is already playing, because becoming a standalone coordinator
    // stops playback. Callers that started the music first pass false.
    if (options.makeStandalone !== false) await this.leaveGroup([coordinatorZoneId], options)

    // One at a time. Doing these concurrently looks obviously better — each
    // takes ~2.6s because Sonos does not answer until the speaker has actually
    // joined — and it is how this got into trouble: three at once and two
    // speakers stopped responding entirely until the HTTP client gave up thirty
    // seconds later.
    const followers = zoneIds.filter((zoneId) => zoneId !== coordinatorZoneId)
    const joins = (async () => {
      for (const zoneId of followers) {
        try {
          await this.requireDevice(zoneId).AVTransportService.SetAVTransportURI({
            InstanceID: 0,
            CurrentURI: followUriFor(coordinatorZoneId),
            CurrentURIMetaData: '',
          })
        } catch (err) {
          this.logger.warn({ err, zoneId }, 'speaker failed to join the group')
        }
      }
    })()

    // Left in flight deliberately: the caller starts the music and uses
    // `awaitGrouping` as the synchronisation point once it has.
    if (options.settle === false) return

    await joins
    await this.awaitGrouping(coordinatorZoneId, zoneIds)
  }

  async awaitGrouping(coordinatorZoneId: string, zoneIds: string[]): Promise<void> {
    await this.waitForTopology(
      () => {
        const group = this.zoneGroups.find((g) => g.coordinator.uuid === coordinatorZoneId)
        if (!group) return false
        const present = new Set(group.members.map((m) => m.uuid))
        return zoneIds.every((id) => present.has(id))
      },
      { coordinatorZoneId, zoneIds },
    )
  }

  async leaveGroup(zoneIds: string[], options: { settle?: boolean } = {}): Promise<void> {
    for (const zoneId of zoneIds) {
      const device = this.deviceByUuid(zoneId)
      if (!device) continue
      const group = this.zoneGroups.find((g) => g.coordinator.uuid === zoneId)
      // Already standalone: nothing to break out of.
      if (group && group.members.filter((m) => !m.Invisible).length === 1) continue
      await device.AVTransportService.BecomeCoordinatorOfStandaloneGroup()
    }
    if (options.settle === false) return
    await this.waitForTopology(
      () =>
        zoneIds.every((id) => {
          const group = this.zoneGroups.find((g) => g.coordinator.uuid === id)
          return !!group
        }),
      { zoneIds },
    )
  }

  /**
   * Sonos applies grouping asynchronously. Setting volumes before topology has
   * settled gets them clobbered by the join, so callers wait here first.
   */
  private async waitForTopology(
    predicate: () => boolean,
    context: Record<string, unknown>,
  ): Promise<void> {
    const deadline = Date.now() + TOPOLOGY_SETTLE_TIMEOUT_MS
    while (Date.now() < deadline) {
      try {
        await this.refreshTopology()
      } catch (err) {
        // A failed read means "not settled yet", never "the grouping failed".
        //
        // Mid-regroup, Sonos briefly reports a group whose coordinator has
        // already left it, and the library rejects the entire snapshot for that
        // one group — `Error parsing ZoneGroup`, thrown from inside a `.map`.
        // The moment we are polling through is exactly when that happens, so
        // letting it escape turned a join that had worked perfectly well into
        // "Speakers could not be grouped as configured".
        this.logger.debug({ err, ...context }, 'topology unreadable while settling')
      }
      if (predicate()) return
      await new Promise((resolve) => setTimeout(resolve, 250))
    }
    this.logger.warn(context, 'topology did not settle within timeout; continuing anyway')
  }

  // --- content (read-only) ------------------------------------------------

  async browse(
    objectId: string,
    options: { start?: number; count?: number } = {},
  ): Promise<DriverBrowseResult> {
    // Raw Browse, then our own DIDL reader — see didl.ts for why the library's
    // parsed form can't be used here (it decodes res and drops r:resMD).
    const { device, response } = await this.fromAnyDevice(async (device) => ({
      device,
      response: await device.ContentDirectoryService.Browse({
        ObjectID: objectId,
        BrowseFlag: 'BrowseDirectChildren',
        Filter: '*',
        StartingIndex: options.start ?? 0,
        RequestedCount: options.count ?? 200,
        SortCriteria: '',
      }),
    }))

    const encoded = typeof response.Result === 'string' ? response.Result : ''
    const entries = parseDidl(encoded)

    return {
      items: entries.map((entry) => ({
        id: entry.id,
        title: entry.title || 'Unknown',
        subtitle: entry.creator ?? entry.album ?? null,
        artist: entry.creator,
        album: entry.album,
        artUrl: entry.albumArtUri
          ? new URL(entry.albumArtUri, `http://${device.Host}:1400`).toString()
          : null,
        isContainer: isContainerClass(entry.upnpClass),
        uri: entry.res,
        // A favourite's resMD is the container's own metadata, which Sonos
        // requires when the container is enqueued.
        metadata: entry.resMD,
      })),
      total: response.TotalMatches ?? entries.length,
    }
  }

  async listMusicServices(): Promise<DriverMusicService[]> {
    if (!this.manager) return []
    const services = await this.fromAnyDevice((device) => device.MusicServicesSubscribed())
    return (services ?? []).map((service) => ({
      id: Number(service.Id),
      name: service.Name ?? String(service.Id),
      serial: String(service.Id),
    }))
  }

  // --- queue (mutating) ---------------------------------------------------

  async getQueue(zoneId: string): Promise<DriverBrowseItem[]> {
    const device = this.coordinatorFor(zoneId)

    // Raw DIDL, for the same reason as browse(): the library's parser
    // percent-decodes <res>, turning `librarytrack%3aa.123` into
    // `librarytrack:a.123`. Sonos then rejects that URI when it is handed back,
    // so a queue read through the parsed path yields tracks that cannot be
    // re-enqueued.
    // Paged, because Sonos returns at most a thousand entries per Browse and
    // says nothing about the ones it left out. A two-thousand-track playlist
    // read in one call comes back looking exactly like a complete queue.
    const entries: DidlEntry[] = []
    let start = 0
    for (;;) {
      const page = await device.ContentDirectoryService.Browse({
        ObjectID: 'Q:0',
        BrowseFlag: 'BrowseDirectChildren',
        Filter: '*',
        StartingIndex: start,
        RequestedCount: QUEUE_PAGE_SIZE,
        SortCriteria: '',
      })
      const pageEntries = parseDidl(typeof page.Result === 'string' ? page.Result : '')
      entries.push(...pageEntries)
      start += pageEntries.length
      if (pageEntries.length === 0 || start >= page.TotalMatches) break
    }

    return entries.map((entry) => ({
      id: entry.id,
      title: entry.title || 'Unknown',
      subtitle: entry.creator ?? entry.album ?? null,
      artist: entry.creator,
      album: entry.album,
      artUrl: entry.albumArtUri
        ? new URL(entry.albumArtUri, `http://${device.Host}:1400`).toString()
        : null,
      isContainer: isContainerClass(entry.upnpClass),
      uri: entry.res,
      // A queue entry has no resMD; its own element is the metadata, and
      // without it a re-enqueued track plays with no title or artist.
      metadata: entry.resMD ?? asMetadataDocument(entry.raw),
    }))
  }

  async clearQueue(zoneId: string): Promise<void> {
    await this.coordinatorFor(zoneId).AVTransportService.RemoveAllTracksFromQueue()
  }

  async seekToTrack(zoneId: string, position: number): Promise<void> {
    await this.coordinatorFor(zoneId).AVTransportService.Seek({
      InstanceID: 0,
      Unit: 'TRACK_NR',
      Target: String(position),
    })
  }

  async removeTrackFromQueue(zoneId: string, position: number): Promise<void> {
    await this.coordinatorFor(zoneId).AVTransportService.RemoveTrackFromQueue({
      InstanceID: 0,
      ObjectID: `Q:0/${position}`,
      UpdateID: 0,
    })
  }

  async addUrisToQueue(
    zoneId: string,
    items: { uri: string; metadata?: string; metadataObject?: unknown }[],
    options: { timeoutMs?: number } = {},
  ): Promise<void> {
    const device = this.coordinatorFor(zoneId)

    // The library fixes its SOAP timeout at 30s, which is fine for a track and
    // not for a container: Sonos expands the whole thing before it answers, and
    // a two-thousand-track playlist measured at 44s on real hardware. The
    // request is reissued here by hand purely to lift that ceiling — same
    // action, same encoding, so it stays interchangeable with the call below.
    if (options.timeoutMs !== undefined) {
      for (const item of items) {
        await this.addUriToQueueSlowly(device, item, options.timeoutMs)
      }
      return
    }

    // One call per item rather than AddMultipleURIsToQueue.
    //
    // The batch call rejects streaming-service track URIs with UPnP 402 in
    // every form tried against a real household — escaped and unescaped URIs,
    // merged DIDL and empty metadata alike — while the single-item call accepts
    // them happily. It is also fast enough not to need batching: measured at
    // roughly 10ms per track, so the twenty-track head of a preset costs about
    // 200ms, well inside the fast-start budget.
    for (const item of items) {
      await device.AVTransportService.AddURIToQueue({
        InstanceID: 0,
        EnqueuedURI: item.uri,
        // An object is serialised and XML-encoded by the transport; a string is
        // inserted verbatim and must already be encoded. Favourites give us the
        // latter, pasted links the former.
        EnqueuedURIMetaData: (item.metadataObject as SonosTrack) ?? item.metadata ?? '',
        DesiredFirstTrackNumberEnqueued: 0,
        EnqueueAsNext: false,
      })
    }
  }

  /**
   * `AddURIToQueue` without the library's 30s ceiling.
   *
   * Encoding follows the library exactly — `XmlHelper.EncodeTrackUri` for the
   * URI, a structured metadata object serialised the same way, a string one
   * inserted verbatim — so the only difference on the wire is how long we are
   * prepared to wait for the answer.
   */
  private async addUriToQueueSlowly(
    device: SonosDevice,
    item: { uri: string; metadata?: string; metadataObject?: unknown },
    timeoutMs: number,
  ): Promise<void> {
    const metadata = item.metadataObject
      ? encodeXml(MetaDataHelper.TrackToMetaData(item.metadataObject as SonosTrack))
      : (item.metadata ?? '')
    const body =
      '<InstanceID>0</InstanceID>' +
      `<EnqueuedURI>${encodeTrackUri(item.uri)}</EnqueuedURI>` +
      `<EnqueuedURIMetaData>${metadata}</EnqueuedURIMetaData>` +
      '<DesiredFirstTrackNumberEnqueued>0</DesiredFirstTrackNumberEnqueued>' +
      '<EnqueueAsNext>0</EnqueueAsNext>'
    const envelope = soapEnvelope('AVTransport', 'AddURIToQueue', body)

    const response = await fetch(`http://${device.Host}:1400/MediaRenderer/AVTransport/Control`, {
      method: 'POST',
      headers: {
        SOAPAction: '"urn:schemas-upnp-org:service:AVTransport:1#AddURIToQueue"',
        'Content-type': 'text/xml; charset=utf8',
      },
      body: envelope,
      signal: AbortSignal.timeout(timeoutMs),
    })
    const text = await response.text()
    if (!response.ok) {
      const code = /<errorCode>(\d+)<\/errorCode>/.exec(text)?.[1]
      throw new Error(
        code
          ? `Sonos error on AddURIToQueue UPnPError ${code}`
          : `Sonos error on AddURIToQueue HTTP ${response.status}`,
      )
    }
  }

  async moveQueueTrack(zoneId: string, from: number, insertBefore: number): Promise<void> {
    await this.coordinatorFor(zoneId).AVTransportService.ReorderTracksInQueue({
      InstanceID: 0,
      StartingIndex: from,
      NumberOfTracks: 1,
      InsertBefore: insertBefore,
      UpdateID: 0,
    })
  }

  async setTransportToQueue(zoneId: string): Promise<void> {
    const device = this.coordinatorFor(zoneId)
    await device.AVTransportService.SetAVTransportURI({
      InstanceID: 0,
      CurrentURI: queueUriFor(device.Uuid),
      CurrentURIMetaData: '',
    })
  }

  async setTransportUri(zoneId: string, uri: string, metadata = ''): Promise<void> {
    await this.coordinatorFor(zoneId).AVTransportService.SetAVTransportURI({
      InstanceID: 0,
      CurrentURI: uri,
      CurrentURIMetaData: metadata,
    })
  }

  async setPlayMode(zoneId: string, mode: DriverPlayMode): Promise<void> {
    await this.coordinatorFor(zoneId).AVTransportService.SetPlayMode({
      InstanceID: 0,
      NewPlayMode: PLAY_MODES[mode],
    })
  }

  async setCrossfade(zoneId: string, enabled: boolean): Promise<void> {
    await this.coordinatorFor(zoneId).AVTransportService.SetCrossfadeMode({
      InstanceID: 0,
      CrossfadeMode: enabled,
    })
  }

  async fetchArt(
    zoneId: string,
    path: string,
  ): Promise<{ body: ArrayBuffer; contentType: string }> {
    const device = this.requireDevice(zoneId)
    const speaker = new URL(`http://${device.Host}:${device.Port}`)
    // `//elsewhere/x` and `/\\elsewhere/x` are both "absolute paths" that resolve
    // to another host entirely, which made this an open proxy.
    const url = new URL(path, speaker)
    if (url.origin !== speaker.origin) throw new Error('Artwork path points off the speaker')
    const response = await fetch(url, { redirect: 'error' })
    if (!response.ok) throw new Error(`Artwork fetch failed with ${response.status}`)
    const contentType = response.headers.get('content-type') ?? 'image/jpeg'
    // Served from our own origin, so anything but an image would run as our page.
    if (!contentType.startsWith('image/')) throw new Error(`Artwork was ${contentType}`)
    return { body: await response.arrayBuffer(), contentType }
  }
}
