import { randomBytes, randomUUID, timingSafeEqual } from 'node:crypto'
import { EventEmitter } from 'node:events'
import {
  PARTY_PLAYED_LIMIT,
  type PartyState,
  type PartyTrack,
  type PartyView,
  type Preset,
} from '@slipmat/shared'
import type { Logger } from '../logger.js'
import { compileBlocklist, isBlocked } from '../presets/blocklist.js'
import { appleSerialIn, appleSong } from '../sonos/apple-music.js'
import type { SonosDriver } from '../sonos/driver.js'
import { isOwnQueueUri, trackIdentity } from '../sonos/uris.js'
import type { SystemStateStore } from '../state/store.js'
import type { CatalogSong } from './itunes.js'
import {
  type PartyEntry,
  type PartyVote,
  planMoves,
  type QueueItem,
  rankUpcoming,
  reconcile,
} from './order.js'

/** Apple Music, as Sonos numbers its services. */
const STATE_KEY = 'party'
const SERIAL_KEY = 'apple_music_serial'
/**
 * Played tracks rejoin behind everything unplayed. Unplayed base orders stay
 * below this; played ones count up from it.
 */
const PLAYED_BASE = 1e12

type PlayedTrack = Pick<
  PartyEntry,
  'id' | 'title' | 'artist' | 'album' | 'artUrl' | 'appleArtUrl' | 'durationSeconds' | 'addedBy'
>

/** Everything a party needs to survive a restart. */
type PartyRecord = {
  id: string
  /** Null for a party started on a queue that was already playing. */
  presetId: string | null
  presetName: string
  groupId: string
  shuffle: boolean
  hideExplicit: boolean
  startedAt: string
  /** In the invite link; needed to reach the party from outside the house. */
  inviteToken: string
  /** The activation is still adding and deduplicating; leave positions alone. */
  filling: boolean
  entries: PartyEntry[]
  /** Entry ids in the speaker's queue order, as last read or arranged. */
  physical: string[]
  currentId: string | null
  /** The queue position playing when `currentId` was last decided. */
  currentNumber: number | null
  votes: PartyVote[]
  /** Most recent last. */
  played: PlayedTrack[]
  nextUnplayed: number
  nextPlayed: number
}

export type PartyEngineDeps = {
  driver: SonosDriver
  store: SystemStateStore
  settings: { get(key: string): string | undefined; set(key: string, value: string): void }
  blocklist: () => import('@slipmat/shared').BlockRule[]
  logger: Logger
  /** Quiet time after a vote before the speaker's queue is rearranged. */
  debounceMs?: number
  /** Never wait longer than this to rearrange, however busy the voting. */
  maxWaitMs?: number
  /** In the last this-many seconds of a song, the next one is fixed. */
  lockSeconds?: number
  /** How many upcoming tracks are kept in order on the speaker. */
  window?: number
  /** How often to look for queue edits made elsewhere. */
  pollMs?: number
  /** Apple's catalogue, for artwork the speaker is slow to give or doesn't have. */
  catalog?: {
    songsById(ids: string[]): Promise<Map<string, CatalogSong>>
    search?(term: string): Promise<CatalogSong[]>
  }
  /**
   * How often to look a library song up in Apple's catalogue by name, for its
   * artwork. Gently: guests' searches share Apple's limit.
   */
  artSearchMs?: number
  now?: () => number
  random?: () => number
}

export class PartyError extends Error {
  constructor(
    message: string,
    readonly status: number,
  ) {
    super(message)
  }
}

/**
 * Runs the one party there can be at a time.
 *
 * The party's own list of tracks decides the order; the speaker's queue is
 * brought into line with it shortly after voting settles, and read back
 * whenever the track changes or every so often, so edits made elsewhere (the
 * Sonos app, the host's own screens) are taken in rather than fought.
 */
export class PartyEngine {
  private readonly emitter = new EventEmitter()
  private record: PartyRecord | null = null
  private readonly logger: Logger
  /** Speaker work, one piece at a time. */
  private queue: Promise<unknown> = Promise.resolve()
  private lookingUpArtwork = false
  private arrangeTimer: NodeJS.Timeout | undefined
  private arrangeDeadline: number | null = null
  private pollTimer: NodeJS.Timeout | undefined
  private lockTimer: NodeJS.Timeout | undefined
  private artSearchTimer: NodeJS.Timeout | undefined
  private searchingArtwork = false
  /** Entries someone's looking at without art yet: looked up before the rest. */
  private readonly artWantedFirst = new Set<string>()
  private lastLocked: string | null = null
  private readonly onStoreChange = () => this.observe()

  constructor(private readonly deps: PartyEngineDeps) {
    this.logger = deps.logger.child({ component: 'party' })
    this.emitter.setMaxListeners(0)
  }

  private now() {
    return (this.deps.now ?? Date.now)()
  }

  // --- lifecycle ------------------------------------------------------------

  start() {
    const saved = this.deps.settings.get(STATE_KEY)
    if (saved) {
      try {
        this.record = JSON.parse(saved) as PartyRecord | null
        // Whatever was filling the queue didn't survive the restart either.
        if (this.record) this.record.filling = false
        // Saved before invite links existed.
        if (this.record && !this.record.inviteToken) this.record.inviteToken = newInviteToken()
      } catch (err) {
        this.logger.warn({ err }, 'ignoring an unreadable saved party')
      }
    }
    this.deps.store.on('change', this.onStoreChange)
    // Songs from someone's own library have no catalogue id, and the speaker
    // can take half a minute over their art. Apple's copy, found by name, is
    // quick, so look for it, one song at a time, those coming up first.
    if (this.deps.catalog?.search) {
      this.artSearchTimer = setInterval(
        () => void this.searchArtwork(),
        this.deps.artSearchMs ?? 5000,
      )
      this.artSearchTimer.unref()
    }
    this.pollTimer = setInterval(() => {
      if (this.record) this.enqueue(() => this.sync({ arrange: true }))
    }, this.deps.pollMs ?? 15_000)
    this.pollTimer.unref()
    // A second's resolution is plenty to notice a song entering its last
    // seconds, which is what flips the next track to locked.
    this.lockTimer = setInterval(() => this.checkLock(), 1000)
    this.lockTimer.unref()
    if (this.record) this.enqueue(() => this.sync({ arrange: true }))
  }

  stop() {
    this.deps.store.off('change', this.onStoreChange)
    clearInterval(this.pollTimer)
    clearInterval(this.lockTimer)
    clearInterval(this.artSearchTimer)
    clearTimeout(this.arrangeTimer)
    this.emitter.removeAllListeners()
  }

  /** Waits for any speaker work in flight. For tests and shutdown. */
  async idle() {
    while (true) {
      const pending = this.queue
      await pending
      if (pending === this.queue) return
    }
  }

  on(event: 'change', listener: () => void) {
    this.emitter.on(event, listener)
  }

  off(event: 'change', listener: () => void) {
    this.emitter.off(event, listener)
  }

  get active(): boolean {
    return this.record !== null
  }

  /** A party preset's queue has started playing. */
  begin(preset: Preset, groupId: string) {
    if (!preset.partyMode) return
    this.record = {
      id: randomUUID(),
      presetId: preset.id,
      presetName: preset.name,
      groupId,
      shuffle: preset.shuffle,
      hideExplicit: preset.partyHideExplicit,
      startedAt: new Date(this.now()).toISOString(),
      inviteToken: newInviteToken(),
      filling: true,
      entries: [],
      physical: [],
      currentId: null,
      currentNumber: null,
      votes: [],
      played: [],
      nextUnplayed: 0,
      nextPlayed: PLAYED_BASE,
    }
    this.logger.info({ presetId: preset.id, groupId }, 'party started')
    this.persist()
    this.enqueue(() => this.sync({ arrange: true }))
  }

  /**
   * Turn what a group is already playing from its queue into a party, without
   * interrupting it.
   *
   * Shuffled, every song but the playing one is mixed together: the queue is
   * often several playlists one after another, and shuffling only what's left
   * after the playing song would leave the rest in long runs. Not shuffled, the
   * songs before the playing one have been heard already, so they go round to
   * the back as if played, and the rest keep their order: the party carries on
   * from where the queue was. Rearranging the queue never stops the song.
   */
  async adopt(groupId: string, options: { hideExplicit: boolean; shuffle: boolean }) {
    if (this.record) throw new PartyError('There’s already a party on', 409)
    const group = this.deps.driver
      .snapshot()
      .groups.find(
        (candidate) =>
          candidate.coordinatorZoneId === groupId || candidate.memberZoneIds.includes(groupId),
      )
    if (!group) throw new PartyError('Those speakers aren’t around right now', 404)
    if (
      !isOwnQueueUri(group.transportUri, group.coordinatorZoneId) ||
      group.queueTrackNumber === null
    ) {
      throw new PartyError('A party needs music playing from the queue', 409)
    }
    // Sonos shuffle off, so the speaker plays the queue in the party's order,
    // and repeat on so the party never runs out. Neither interrupts the song.
    await this.deps.driver.setPlayMode(group.coordinatorZoneId, 'REPEAT_ALL')

    const record: PartyRecord = {
      id: randomUUID(),
      presetId: null,
      presetName: 'Party',
      groupId: group.coordinatorZoneId,
      shuffle: options.shuffle,
      hideExplicit: options.hideExplicit,
      startedAt: new Date(this.now()).toISOString(),
      inviteToken: newInviteToken(),
      filling: false,
      entries: [],
      physical: [],
      currentId: null,
      currentNumber: null,
      votes: [],
      played: [],
      nextUnplayed: 0,
      nextPlayed: PLAYED_BASE,
    }
    this.record = record
    this.logger.info({ groupId: record.groupId }, 'party started on the playing queue')
    await this.enqueue(async () => {
      await this.sync({ arrange: false })
      if (this.record !== record || !record.currentId) return
      // Already scattered as they were read in.
      if (record.shuffle) return this.sync({ arrange: true })
      const current = record.physical.indexOf(record.currentId)
      for (const id of record.physical.slice(0, current)) {
        const entry = record.entries.find((candidate) => candidate.id === id)
        if (entry) entry.baseOrder = record.nextPlayed++
      }
      await this.sync({ arrange: true })
    })
  }

  /** Read the speaker's queue back now rather than at the next poll. */
  refresh(): Promise<void> {
    return this.enqueue(() => this.sync({ arrange: true }))
  }

  /** The activation has finished with the queue; it can be rearranged now. */
  queueFilled(presetId: string) {
    if (this.record?.presetId !== presetId || !this.record.filling) return
    this.record.filling = false
    this.enqueue(() => this.sync({ arrange: true }))
  }

  /** Another preset is taking over these speakers. */
  replacing(zoneIds: string[]) {
    if (!this.record) return
    const group = this.group()
    const partyZones = new Set(group?.memberZoneIds ?? [this.record.groupId])
    if (zoneIds.some((zone) => partyZones.has(zone))) this.end('another preset took over')
  }

  end(reason: string) {
    if (!this.record) return
    this.logger.info({ presetId: this.record.presetId, reason }, 'party ended')
    this.record = null
    clearTimeout(this.arrangeTimer)
    this.arrangeTimer = undefined
    this.arrangeDeadline = null
    // Tell everyone watching, or guests keep seeing a party that's over.
    this.changed()
  }

  /**
   * A new invite link, for when the old one has got out. Guests already in
   * keep going: they're sent the new token with the next update.
   */
  resetInvite(): string {
    const record = this.requireParty()
    record.inviteToken = newInviteToken()
    this.logger.info('party invite link reset')
    this.changed()
    return record.inviteToken
  }

  /** Is this the current party's invite token? */
  acceptsInvite(token: string | null | undefined): boolean {
    const expected = this.record?.inviteToken
    if (!expected || !token) return false
    const a = Buffer.from(token)
    const b = Buffer.from(expected)
    return a.length === b.length && timingSafeEqual(a, b)
  }

  /**
   * Is this speaker artwork part of the party? Guests outside the house may
   * only fetch the party's own art, never any other page on a speaker.
   */
  showsArt(zone: string, path: string): boolean {
    const record = this.record
    if (!record) return false
    const wanted = `/api/art?zone=${encodeURIComponent(zone)}&path=${encodeURIComponent(path)}`
    return [...record.entries, ...record.played].some((entry) => this.artUrl(entry) === wanted)
  }

  /** The speaker art for what's playing and everything coming up, in order, to fetch ahead. */
  artComingUp(count = Number.POSITIVE_INFINITY): { zoneId: string; path: string }[] {
    const record = this.record
    if (!record) return []
    const current = record.entries.find((entry) => entry.id === record.currentId)
    return [...(current ? [current] : []), ...this.upcomingOrder().slice(0, count)]
      .filter((entry) => !entry.appleArtUrl && !entry.addedBy && entry.artUrl)
      .flatMap((entry) => {
        try {
          const parsed = new URL(entry.artUrl as string)
          return [{ zoneId: record.groupId, path: `${parsed.pathname}${parsed.search}` }]
        } catch {
          return []
        }
      })
  }

  // --- what guests see --------------------------------------------------------

  /** Everything but the public address, which the routes know. */
  view(deviceId: string | null, isHost: boolean): Omit<PartyState, 'publicUrl'> {
    const record = this.record
    if (!record) return { party: null, isHost }
    const group = this.group()
    const state = this.deps.store.current
    const names = (group?.memberZoneIds ?? [record.groupId])
      .map((id) => state.zones.find((zone) => zone.id === id)?.name)
      .filter((name): name is string => !!name)
    const byId = new Map(record.entries.map((entry) => [entry.id, entry]))
    const current = record.currentId ? byId.get(record.currentId) : undefined
    const upcoming = this.upcomingOrder()
    const locked = this.lockedId()

    const track = (entry: PlayedTrack, options: { votable: boolean }): PartyTrack => {
      const votes = options.votable ? record.votes.filter((vote) => vote.trackId === entry.id) : []
      return {
        id: entry.id,
        title: entry.title,
        artist: entry.artist,
        album: entry.album,
        artUrl: this.artUrl(entry),
        durationSeconds: entry.durationSeconds,
        votes: votes.length,
        votedByMe: deviceId !== null && votes.some((vote) => vote.deviceId === deviceId),
        addedByGuest: entry.addedBy !== null,
        locked: options.votable && entry.id === locked,
      }
    }

    const view: PartyView = {
      id: record.id,
      presetId: record.presetId,
      presetName: record.presetName,
      groupId: record.groupId,
      groupName: names.length > 2 ? `${names[0]} + ${names.length - 1}` : names.join(' + '),
      transportState: group?.transportState ?? 'STOPPED',
      positionSeconds: group?.positionSeconds ?? null,
      positionAt: new Date(this.now()).toISOString(),
      current: current ? track(current, { votable: false }) : null,
      played: record.played
        .slice(-PARTY_PLAYED_LIMIT)
        .map((entry) => track(entry, { votable: false })),
      upcoming: upcoming.map((entry) => track(entry, { votable: true })),
      canAdd: this.appleSerial() !== null,
      hideExplicit: record.hideExplicit,
      inviteToken: record.inviteToken,
    }
    return { party: view, isHost }
  }

  /** Is this song (by catalogue id) already coming up? Its party track id if so. */
  queuedTrackId(appleMusicId: string): string | null {
    const wanted = `song:${appleMusicId}`
    return this.upcomingOrder().find((entry) => trackIdentity(entry.uri) === wanted)?.id ?? null
  }

  get hideExplicit(): boolean {
    return this.record?.hideExplicit ?? false
  }

  blocked(song: Pick<CatalogSong, 'title' | 'artist' | 'album'>): boolean {
    return isBlocked(song, compileBlocklist(this.deps.blocklist(), this.logger))
  }

  // --- guest actions ------------------------------------------------------------

  /** Add or take back this device's vote. Returns whether it now votes for the track. */
  toggleVote(deviceId: string, trackId: string): boolean {
    const record = this.requireParty()
    if (trackId === record.currentId) throw new PartyError('That song is already playing', 409)
    if (!record.entries.some((entry) => entry.id === trackId)) {
      throw new PartyError('That song is no longer in the queue', 404)
    }
    if (trackId === this.lockedId()) throw new PartyError('That song is up next already', 409)
    const index = record.votes.findIndex(
      (vote) => vote.trackId === trackId && vote.deviceId === deviceId,
    )
    if (index >= 0) record.votes.splice(index, 1)
    else record.votes.push({ trackId, deviceId, at: this.now() })
    this.changed()
    this.scheduleArrange()
    return index < 0
  }

  /**
   * Add a song from search with a vote from whoever added it. A song already
   * coming up gets the vote instead of a second copy.
   */
  async add(deviceId: string, song: CatalogSong): Promise<string> {
    const record = this.requireParty()
    if (record.hideExplicit && song.explicit) {
      throw new PartyError('Explicit songs are switched off for this party', 403)
    }
    if (this.blocked(song)) throw new PartyError("That song can't be played here", 403)

    const existing = this.queuedTrackId(song.appleMusicId)
    if (existing) {
      if (!record.votes.some((vote) => vote.trackId === existing && vote.deviceId === deviceId)) {
        this.toggleVote(deviceId, existing)
      }
      return existing
    }

    const serial = this.appleSerial()
    if (serial === null) throw new PartyError('Apple Music isn’t set up on this system yet', 409)
    const { uri, metadata } = appleSong(song, serial)
    const entry: PartyEntry = {
      id: randomUUID(),
      uri,
      title: song.title,
      artist: song.artist,
      album: song.album,
      artUrl: song.artUrl,
      durationSeconds: song.durationSeconds,
      baseOrder: record.nextUnplayed++,
      addedBy: deviceId,
    }

    await this.enqueue(async () => {
      await this.deps.driver.addUrisToQueue(record.groupId, [
        { uri, ...(metadata ? { metadata } : {}) },
      ])
      // Not in `physical` yet: the read-back finds it at the end of the queue.
      record.entries.push(entry)
      record.votes.push({ trackId: entry.id, deviceId, at: this.now() })
      await this.sync({ arrange: true })
    })
    return entry.id
  }

  /** Host only: take a song out of the queue. */
  async remove(trackId: string) {
    const record = this.requireParty()
    if (trackId === record.currentId)
      throw new PartyError('Skip the song that’s playing instead', 409)
    await this.enqueue(async () => {
      await this.sync({ arrange: false })
      const position = record.physical.indexOf(trackId)
      if (position < 0) return
      await this.deps.driver.removeTrackFromQueue(record.groupId, position + 1)
      await this.sync({ arrange: true })
    })
  }

  // --- keeping the speaker in line ------------------------------------------------

  private requireParty(): PartyRecord {
    if (!this.record) throw new PartyError('There’s no party on', 404)
    return this.record
  }

  private group() {
    if (!this.record) return undefined
    const id = this.record.groupId
    return this.deps.driver.snapshot().groups.find((group) => group.coordinatorZoneId === id)
  }

  /** Store changes: notice the track moving on, or the party's speakers being put to other use. */
  private observe() {
    const record = this.record
    if (!record) return
    const group = this.group()
    if (!group) {
      // Only a group that's gone for good ends it: a speaker briefly missing
      // from the topology (a firmware hiccup, a reboot) shouldn't.
      if (this.deps.driver.snapshot().ready) this.end('its speakers were regrouped')
      return
    }
    if (group.transportUri && !isOwnQueueUri(group.transportUri, group.coordinatorZoneId)) {
      this.end('something else started playing')
      return
    }
    if (group.queueTrackNumber !== record.currentNumber) {
      this.enqueue(() => this.sync({ arrange: true }))
    }
    this.emitter.emit('change')
  }

  private checkLock() {
    if (!this.record) return
    const locked = this.lockedId()
    if (locked !== this.lastLocked) {
      this.lastLocked = locked
      this.emitter.emit('change')
    }
  }

  /**
   * The track that will play next whatever happens, because the current one is
   * nearly over and the speaker may already be buffering it.
   */
  private lockedId(): string | null {
    const record = this.record
    if (!record?.currentId) return null
    const group = this.group()
    const current = record.entries.find((entry) => entry.id === record.currentId)
    const duration = group?.currentTrack?.durationSeconds ?? current?.durationSeconds ?? null
    const position = group?.positionSeconds ?? null
    if (duration === null || position === null || group?.transportState !== 'PLAYING') return null
    if (duration - position > (this.deps.lockSeconds ?? 3)) return null
    const index = record.physical.indexOf(record.currentId)
    return record.physical[index + 1] ?? null
  }

  /** Everything still to play, in the order it will. */
  private upcomingOrder(): PartyEntry[] {
    const record = this.record
    if (!record) return []
    const others = record.entries.filter((entry) => entry.id !== record.currentId)
    const ranked = rankUpcoming(others, record.votes)
    const locked = this.lockedId()
    if (!locked) return ranked
    const lockedEntry = ranked.find((entry) => entry.id === locked)
    return lockedEntry ? [lockedEntry, ...ranked.filter((entry) => entry.id !== locked)] : ranked
  }

  private scheduleArrange() {
    const debounce = this.deps.debounceMs ?? 2000
    const now = this.now()
    this.arrangeDeadline ??= now + (this.deps.maxWaitMs ?? 6000)
    const wait = Math.max(0, Math.min(debounce, this.arrangeDeadline - now))
    clearTimeout(this.arrangeTimer)
    this.arrangeTimer = setTimeout(() => {
      this.arrangeTimer = undefined
      this.arrangeDeadline = null
      this.enqueue(() => this.sync({ arrange: true }))
    }, wait)
    this.arrangeTimer.unref?.()
  }

  private enqueue<T>(work: () => Promise<T>): Promise<T> {
    const run = this.queue.then(work, work)
    this.queue = run.catch((err) => this.logger.warn({ err }, 'party queue work failed'))
    return run
  }

  /**
   * Read the speaker's queue back, take in whatever changed, and (if `arrange`)
   * move tracks so the next few are in vote order.
   */
  private async sync(options: { arrange: boolean }) {
    const record = this.record
    if (!record) return
    const group = this.group()
    if (!group) return

    const items = await this.deps.driver.getQueue(record.groupId)
    // The party may have ended while the speaker answered.
    if (this.record !== record) return
    const queue: QueueItem[] = items
      .filter((item) => item.uri)
      .map((item) => ({
        uri: item.uri!,
        title: item.title,
        artist: item.artist ?? null,
        album: item.album,
        artUrl: item.artUrl,
        durationSeconds: null,
      }))

    const random = this.deps.random ?? Math.random
    const result = reconcile({
      queue,
      entries: record.entries,
      physical: record.physical,
      identity: trackIdentity,
      newId: () => randomUUID(),
      // Shuffled parties scatter what the preset queues; others keep its order.
      nextBaseOrder: () => (record.shuffle ? random() * PLAYED_BASE : record.nextUnplayed++),
    })
    record.entries = result.entries
    record.physical = result.physical
    if (result.removed.length > 0) {
      const gone = new Set(result.removed)
      record.votes = record.votes.filter((vote) => !gone.has(vote.trackId))
    }

    const playing = this.group()
    const number = playing?.queueTrackNumber ?? null
    const currentId = currentEntry(record, number, playing?.currentTrackUri ?? null)
    if (currentId !== record.currentId) this.moveOn(record, currentId)
    // The queue doesn't say how long songs are; the speaker does for the one playing. Kept on the
    // entry, so the party shows the song's progress, and still knows it when the song comes round
    // again.
    const playingFor = playing?.currentTrack?.durationSeconds ?? null
    const nowPlaying = record.entries.find((entry) => entry.id === record.currentId)
    if (nowPlaying && playingFor && nowPlaying.durationSeconds !== playingFor) {
      nowPlaying.durationSeconds = playingFor
      this.persist()
    }
    record.currentNumber = number

    if (options.arrange && record.currentId && !record.filling) {
      const wanted = this.upcomingOrder().map((entry) => entry.id)
      const plan = planMoves({
        physical: record.physical,
        currentId: record.currentId,
        wanted,
        window: this.deps.window ?? 30,
      })
      for (const move of plan.moves) {
        if (this.record !== record) return
        await this.deps.driver.moveQueueTrack(record.groupId, move.from, move.insertBefore)
      }
      record.physical = plan.physical
      record.currentNumber = record.physical.indexOf(record.currentId) + 1
      if (plan.moves.length > 0) {
        this.logger.debug({ moves: plan.moves.length }, 'rearranged the party queue')
      }
    }
    this.rememberSerial(record)
    this.changed()
    void this.lookUpArtwork(record)
  }

  /** Fetch Apple's artwork for songs that haven't been looked up, a batch at a time. */
  private async lookUpArtwork(record: PartyRecord) {
    const catalog = this.deps.catalog
    if (!catalog || this.lookingUpArtwork) return
    const pending = record.entries.filter(
      (entry) => entry.appleArtUrl === undefined && catalogueIdOf(entry.uri),
    )
    if (pending.length === 0) return
    this.lookingUpArtwork = true
    try {
      const songs = await catalog.songsById(pending.map((entry) => catalogueIdOf(entry.uri)!))
      if (this.record !== record) return
      for (const entry of pending) {
        entry.appleArtUrl = songs.get(catalogueIdOf(entry.uri)!)?.artUrl ?? null
      }
      this.changed()
    } catch (err) {
      // The speaker's art still shows; try again at the next sync.
      this.logger.debug({ err }, 'party artwork lookup failed')
    } finally {
      this.lookingUpArtwork = false
    }
  }

  /**
   * Someone's waiting on the speaker for this art. If it's a library song
   * Apple hasn't been asked about yet, ask about it next.
   */
  artWanted(path: string) {
    const record = this.record
    if (!record) return
    const wanted = `/api/art?zone=${encodeURIComponent(record.groupId)}&path=${encodeURIComponent(path)}`
    const entry = record.entries.find(
      (candidate) => candidate.appleArtUrl === undefined && this.artUrl(candidate) === wanted,
    )
    if (entry) this.artWantedFirst.add(entry.id)
  }

  private async searchArtwork() {
    const record = this.record
    const search = this.deps.catalog?.search
    if (!record || !search || this.searchingArtwork) return
    const searchable = (entry: PartyEntry) =>
      entry.appleArtUrl === undefined &&
      !entry.addedBy &&
      !catalogueIdOf(entry.uri) &&
      !!entry.title &&
      !!entry.artist
    const current = record.entries.find((entry) => entry.id === record.currentId)
    const inOrder = [...(current ? [current] : []), ...this.upcomingOrder()]
    const wantedFirst = inOrder.filter((entry) => this.artWantedFirst.has(entry.id))
    const next = [...wantedFirst, ...inOrder].find(searchable)
    for (const entry of wantedFirst) if (!searchable(entry)) this.artWantedFirst.delete(entry.id)
    if (!next) return
    this.artWantedFirst.delete(next.id)
    this.searchingArtwork = true
    try {
      const songs = await search.call(this.deps.catalog, searchTermFor(next.title!, next.artist!))
      if (this.record !== record) return
      const match = songs.find((song) => sameSong(next, song))
      next.appleArtUrl = match?.artUrl ?? null
      // Nothing to show anyone when there's no match; just don't ask again.
      if (next.appleArtUrl) this.changed()
      else this.persist()
    } catch (err) {
      this.logger.debug({ err }, 'party artwork search failed')
    } finally {
      this.searchingArtwork = false
    }
  }

  /** The current track changed: the old one joins the played list and goes to the back. */
  private moveOn(record: PartyRecord, currentId: string | null) {
    const previous = record.entries.find((entry) => entry.id === record.currentId)
    if (previous) {
      const { id, title, artist, album, artUrl, appleArtUrl, durationSeconds, addedBy } = previous
      record.played.push({
        id,
        title,
        artist,
        album,
        artUrl,
        appleArtUrl,
        durationSeconds,
        addedBy,
      })
      record.played = record.played.slice(-PARTY_PLAYED_LIMIT)
      previous.baseOrder = record.nextPlayed++
    }
    // Votes are spent once a song plays, whether it got there by votes or not.
    record.votes = record.votes.filter(
      (vote) => vote.trackId !== record.currentId && vote.trackId !== currentId,
    )
    record.currentId = currentId
  }

  /** The Apple Music account serial guest songs need, read off what's queued. */
  private appleSerial(): string | null {
    for (const entry of this.record?.entries ?? []) {
      const serial = appleSerialIn(entry.uri)
      if (serial) return serial
    }
    return this.deps.settings.get(SERIAL_KEY) ?? null
  }

  private rememberSerial(record: PartyRecord) {
    for (const entry of record.entries) {
      const serial = appleSerialIn(entry.uri)
      if (serial) {
        if (this.deps.settings.get(SERIAL_KEY) !== serial)
          this.deps.settings.set(SERIAL_KEY, serial)
        return
      }
    }
  }

  private artUrl(entry: PlayedTrack): string | null {
    if (entry.appleArtUrl) return entry.appleArtUrl
    if (!entry.artUrl) return null
    if (entry.addedBy) return entry.artUrl
    // The speaker's own art: through the server's proxy, as everywhere else.
    try {
      const parsed = new URL(entry.artUrl)
      const path = `${parsed.pathname}${parsed.search}`
      return `/api/art?zone=${encodeURIComponent(this.record?.groupId ?? '')}&path=${encodeURIComponent(path)}`
    } catch {
      return null
    }
  }

  /** Send everyone watching the party again, for something outside it that they show. */
  republish() {
    if (this.record) this.emitter.emit('change')
  }

  private changed() {
    this.persist()
    this.emitter.emit('change')
  }

  private persist() {
    this.deps.settings.set(STATE_KEY, JSON.stringify(this.record))
  }
}

/** A name, folded so the speaker's and Apple's spellings of it compare equal. */
function fold(name: string): string {
  return name
    .normalize('NFKD')
    .replace(/[\u0300-\u036f]/g, '')
    .toLowerCase()
    .replace(/[([].*?[)\]]/g, ' ')
    .replace(/\s-\s.*$/, ' ')
    .replace(/&/g, ' and ')
    .replace(/[^a-z0-9]+/g, ' ')
    .trim()
}

function searchTermFor(title: string, artist: string): string {
  return `${fold(title)} ${fold(artist)}`.slice(0, 100)
}

/**
 * Is this catalogue song the library song? The same title, give or take a
 * "(Remastered)" or "- Live", by an artist one of them names.
 */
export function sameSong(
  entry: { title: string | null; artist: string | null },
  song: Pick<CatalogSong, 'title' | 'artist'>,
): boolean {
  if (!entry.title || !entry.artist) return false
  if (fold(entry.title) !== fold(song.title)) return false
  const ours = fold(entry.artist)
  const theirs = fold(song.artist)
  return !!ours && !!theirs && (ours.includes(theirs) || theirs.includes(ours))
}

/** Long enough not to be guessed, short enough for a tidy QR code. */
function newInviteToken(): string {
  return randomBytes(12).toString('base64url')
}

/**
 * The Apple Music catalogue id behind a queued song, when there is one: a
 * catalogue song, or a library song that's in the catalogue (`librarytrack:a.…`).
 */
export function catalogueIdOf(uri: string): string | null {
  const identity = trackIdentity(uri)
  return identity?.match(/^(?:song:|librarytrack:a\.)(\d+)$/)?.[1] ?? null
}

/**
 * Which entry is playing.
 *
 * The queue position says, unless it's stale: moving a played song from in
 * front of the current one to behind it shifts the current one down a place,
 * and the speaker reports its new position only a moment later. Read in that
 * gap, the position names the neighbouring song, and the party would think the
 * song had changed. So the playing song's identity has the final say, and the
 * position only picks between copies of it.
 */
function currentEntry(
  record: PartyRecord,
  number: number | null,
  uri: string | null,
): string | null {
  if (number === null) return null
  const atNumber = record.physical[number - 1] ?? null
  const playing = trackIdentity(uri)
  if (!playing) return atNumber
  const identityOf = (id: string) =>
    trackIdentity(record.entries.find((entry) => entry.id === id)?.uri)
  if (atNumber && identityOf(atNumber) === playing) return atNumber
  const copies = record.physical
    .map((id, index) => ({ id, index }))
    .filter(({ id }) => identityOf(id) === playing)
  if (copies.length === 0) return atNumber
  const known = copies.find(({ id }) => id === record.currentId)
  if (known) return known.id
  copies.sort((a, b) => Math.abs(a.index - (number - 1)) - Math.abs(b.index - (number - 1)))
  return copies[0]!.id
}
