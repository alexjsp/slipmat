import { randomBytes, randomInt } from 'node:crypto'
import {
  type Blocklist,
  blocklistSchema,
  type HomeKitZone,
  homekitZonesSchema,
} from '@slipmat/shared'
import { eq } from 'drizzle-orm'
import type { Db, DbTx } from './db/index.js'
import { settings } from './db/schema.js'
import { ChangeCounter } from './sync/changes.js'

/** Reserved webhook token for the system-wide Pause All Music action. */
const PAUSE_ALL_TOKEN_KEY = 'pause_all_token'
/** Reserved webhook token for the system-wide Mute All action. */
const MUTE_ALL_TOKEN_KEY = 'mute_all_token'
const HOMEKIT_MUTE_ZONES_KEY = 'homekit_mute_zones'
const HOMEKIT_VOLUME_ZONES_KEY = 'homekit_volume_zones'
const BLOCKLIST_KEY = 'blocklist'
/** When the blocklist was last written, and the change counter at the time. */
const BLOCKLIST_UPDATED_AT_KEY = 'blocklist_updated_at'
const BLOCKLIST_CHANGE_SEQ_KEY = 'blocklist_change_seq'
const TIMEZONE_KEY = 'time_zone'
const SESSION_SECRET_KEY = 'session_secret'
const HOMEKIT_PIN_KEY = 'homekit_pin'
const SESSIONS_KEY = 'sessions'

/** A signed-in browser. `tag` binds it to the password it was issued under. */
export type StoredSession = { expiresAt: number; tag: string }

/** HAP refuses these outright as too guessable. */
const DISALLOWED_PINS = new Set([
  '12345678',
  '87654321',
  ...'0123456789'.split('').map((d) => d.repeat(8)),
])

/** Does the platform recognise this as an IANA zone? */
export function isValidTimeZone(value: string): boolean {
  try {
    new Intl.DateTimeFormat('en-GB', { timeZone: value })
    return true
  } catch {
    return false
  }
}

/** The blocklist with what sync needs to know about its last write. */
export type BlocklistState = {
  rules: Blocklist
  /** Null when it has never been written since sync existed. */
  updatedAt: string | null
  changeSeq: number
}

export class SettingsStore {
  constructor(
    private readonly db: Db,
    private readonly changes: ChangeCounter = new ChangeCounter(db),
  ) {}

  get(key: string): string | undefined {
    return this.db.select().from(settings).where(eq(settings.key, key)).get()?.value
  }

  set(key: string, value: string): void {
    setIn(this.db, key, value)
  }

  /**
   * Stable across restarts — a webhook URL saved into Shortcuts or Node-RED has
   * to keep working, so this is generated once and then persisted.
   */
  pauseAllToken(): string {
    return this.stableToken(PAUSE_ALL_TOKEN_KEY)
  }

  regeneratePauseAllToken(): string {
    return this.newToken(PAUSE_ALL_TOKEN_KEY)
  }

  /** Same contract as the Pause All token. */
  muteAllToken(): string {
    return this.stableToken(MUTE_ALL_TOKEN_KEY)
  }

  regenerateMuteAllToken(): string {
    return this.newToken(MUTE_ALL_TOKEN_KEY)
  }

  private stableToken(key: string): string {
    return this.get(key) ?? this.newToken(key)
  }

  private newToken(key: string): string {
    const token = randomBytes(24).toString('base64url')
    this.set(key, token)
    return token
  }

  /**
   * Rooms exposed to HomeKit as their own mute switch. Opt-in, so a big house
   * doesn't get a tile per room it never asked for. A settings row rather than
   * a table, like sessions: it is a short list and keeps this migration-free.
   */
  homekitMuteZones(): HomeKitZone[] {
    return this.zoneList(HOMEKIT_MUTE_ZONES_KEY)
  }

  setHomekitMuteZones(zones: HomeKitZone[]): void {
    this.set(HOMEKIT_MUTE_ZONES_KEY, JSON.stringify(zones))
  }

  /** Rooms exposed to HomeKit as a volume dimmer. Opt-in for the same reason. */
  homekitVolumeZones(): HomeKitZone[] {
    return this.zoneList(HOMEKIT_VOLUME_ZONES_KEY)
  }

  setHomekitVolumeZones(zones: HomeKitZone[]): void {
    this.set(HOMEKIT_VOLUME_ZONES_KEY, JSON.stringify(zones))
  }

  private zoneList(key: string): HomeKitZone[] {
    const raw = this.get(key)
    if (!raw) return []
    try {
      const parsed = homekitZonesSchema.safeParse(JSON.parse(raw))
      return parsed.success ? parsed.data : []
    } catch {
      return []
    }
  }

  /**
   * Signs session cookies when SLIPMAT_SESSION_SECRET isn't set. Persisted so a
   * restart doesn't sign everyone out.
   */
  sessionSecret(): string {
    const existing = this.get(SESSION_SECRET_KEY)
    if (existing) return existing
    const secret = randomBytes(32).toString('base64url')
    this.set(SESSION_SECRET_KEY, secret)
    return secret
  }

  /**
   * Live login sessions, by id. A settings row rather than a table: a household
   * has a handful of browsers, and this keeps it free of a migration.
   */
  sessions(): Record<string, StoredSession> {
    const raw = this.get(SESSIONS_KEY)
    if (!raw) return {}
    try {
      return JSON.parse(raw) as Record<string, StoredSession>
    } catch {
      // A damaged row signs everyone out rather than locking everyone out.
      return {}
    }
  }

  setSessions(sessions: Record<string, StoredSession>): void {
    this.set(SESSIONS_KEY, JSON.stringify(sessions))
  }

  /**
   * HomeKit pairing code when SLIPMAT_HOMEKIT_PIN isn't set.
   *
   * Generated rather than defaulted: the old default was HAP-NodeJS's example
   * PIN, which anyone on the network could use to pair before the owner did.
   * Kept, because pairing more devices later needs the same code.
   */
  homekitPin(): string {
    const existing = this.get(HOMEKIT_PIN_KEY)
    if (existing) return existing
    let digits: string
    do {
      digits = String(randomInt(0, 100_000_000)).padStart(8, '0')
    } while (DISALLOWED_PINS.has(digits))
    const pin = `${digits.slice(0, 3)}-${digits.slice(3, 5)}-${digits.slice(5)}`
    this.set(HOMEKIT_PIN_KEY, pin)
    return pin
  }

  /**
   * Music never to play, whichever preset asks for it.
   *
   * Parsed defensively: this is the only thing standing between a hand-edited
   * or half-written settings row and every activation throwing.
   */
  blocklist(): Blocklist {
    const raw = this.get(BLOCKLIST_KEY)
    if (!raw) return []
    const parsed = blocklistSchema.safeParse(JSON.parse(raw))
    return parsed.success ? parsed.data : []
  }

  /**
   * The zone every schedule and time-based rule is read in.
   *
   * Stored rather than taken from the host because the host is a container:
   * left alone it is UTC, which is how "07:30" quietly became 06:30 in summer.
   * Falls back to whatever the environment said, and ignores a stored value the
   * platform no longer recognises rather than throwing on every scheduler tick.
   */
  timeZone(fallback: string): string {
    const stored = this.get(TIMEZONE_KEY)
    return stored && isValidTimeZone(stored) ? stored : fallback
  }

  setTimeZone(value: string): void {
    this.set(TIMEZONE_KEY, value)
  }

  /** `updatedAt` is now unless a paired device says when its copy was edited. */
  setBlocklist(rules: Blocklist, updatedAt: string = new Date().toISOString()): void {
    this.changes.write((tx, seq) => {
      setIn(tx, BLOCKLIST_KEY, JSON.stringify(rules))
      setIn(tx, BLOCKLIST_UPDATED_AT_KEY, updatedAt)
      setIn(tx, BLOCKLIST_CHANGE_SEQ_KEY, String(seq))
    })
  }

  blocklistState(): BlocklistState {
    return {
      rules: this.blocklist(),
      updatedAt: this.get(BLOCKLIST_UPDATED_AT_KEY) ?? null,
      changeSeq: Number(this.get(BLOCKLIST_CHANGE_SEQ_KEY) ?? 0) || 0,
    }
  }
}

function setIn(db: Pick<DbTx, 'insert'>, key: string, value: string): void {
  db.insert(settings)
    .values({ key, value })
    .onConflictDoUpdate({ target: settings.key, set: { value } })
    .run()
}
