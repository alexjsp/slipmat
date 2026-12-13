import { createHash, randomBytes, randomUUID } from 'node:crypto'
import type { Device } from '@slipmat/shared'
import { asc, eq } from 'drizzle-orm'
import type { Db } from './db/index.js'
import { devices } from './db/schema.js'

/** How stale `lastSeenAt` may get before a request bothers to write it again. */
const LAST_SEEN_RESOLUTION_MS = 60_000

/**
 * Paired devices (the iOS app), each holding a bearer token.
 *
 * Only a SHA-256 of the token is kept. The token is 32 random bytes, so there
 * is nothing for a slow, salted hash to protect against, and a fast one can be
 * looked up by index on every request.
 */
export class DeviceStore {
  constructor(
    private readonly db: Db,
    private readonly now: () => number = Date.now,
  ) {}

  pair(name: string): { deviceId: string; token: string } {
    const deviceId = randomUUID()
    const token = randomBytes(32).toString('base64url')
    this.db
      .insert(devices)
      .values({
        id: deviceId,
        name,
        tokenHash: hashToken(token),
        createdAt: new Date(this.now()).toISOString(),
      })
      .run()
    return { deviceId, token }
  }

  list(): Device[] {
    return this.db
      .select({
        id: devices.id,
        name: devices.name,
        createdAt: devices.createdAt,
        lastSeenAt: devices.lastSeenAt,
      })
      .from(devices)
      .orderBy(asc(devices.createdAt))
      .all()
  }

  revoke(id: string): boolean {
    return this.db.delete(devices).where(eq(devices.id, id)).run().changes > 0
  }

  /** The device this token belongs to, noting that it was just seen. */
  authenticate(token: string): Device | undefined {
    const row = this.db
      .select()
      .from(devices)
      .where(eq(devices.tokenHash, hashToken(token)))
      .get()
    if (!row) return undefined

    const now = this.now()
    const lastSeen = row.lastSeenAt ? Date.parse(row.lastSeenAt) : 0
    let lastSeenAt = row.lastSeenAt
    // At most once a minute: a device syncing over a WebSocket and a burst of
    // pushes should not turn every request into a write.
    if (now - lastSeen >= LAST_SEEN_RESOLUTION_MS) {
      lastSeenAt = new Date(now).toISOString()
      this.db.update(devices).set({ lastSeenAt }).where(eq(devices.id, row.id)).run()
    }
    return { id: row.id, name: row.name, createdAt: row.createdAt, lastSeenAt }
  }
}

function hashToken(token: string): string {
  return createHash('sha256').update(token).digest('hex')
}
