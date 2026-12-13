import type { FastifyReply } from 'fastify'
import type { SonosDriver } from './driver.js'

export type Art = { body: ArrayBuffer; contentType: string }

export type ArtCacheOptions = {
  /** How long a request waits for the speaker before giving up for now. */
  waitMs?: number
  /** How long "the speaker has no art for this" is believed. */
  missingForMs?: number
  /** Stop keeping art past this many bytes, oldest first. */
  maxBytes?: number
  /** At most this many fetches on one speaker at once. */
  perSpeaker?: number
  now?: () => number
}

export class ArtUnavailable extends Error {
  constructor(readonly reason: 'missing' | 'slow') {
    super(reason === 'slow' ? 'The speaker is slow to find this artwork' : 'No artwork')
  }
}

/**
 * Speaker artwork, kept once fetched.
 *
 * A speaker can take half a minute to produce art for a song from someone's
 * Apple Music library, fetching it from Apple as it goes, and a browser has
 * only a handful of connections to a server: a page of slow art would hold up
 * everything else, votes included. So a request waits a few seconds at most,
 * while the fetch carries on and keeps what it gets for next time, and the
 * art for what's coming up can be fetched before anyone asks.
 */
export class ArtCache {
  private readonly kept = new Map<string, Art>()
  private readonly missing = new Map<string, number>()
  private readonly inFlight = new Map<string, Promise<Art>>()
  private readonly running = new Map<string, number>()
  private readonly waiting = new Map<string, (() => void)[]>()
  private bytes = 0
  private readonly waitMs: number
  private readonly missingForMs: number
  private readonly maxBytes: number
  private readonly perSpeaker: number
  private readonly now: () => number

  constructor(
    private readonly driver: Pick<SonosDriver, 'fetchArt'>,
    options: ArtCacheOptions = {},
  ) {
    this.waitMs = options.waitMs ?? 4000
    this.missingForMs = options.missingForMs ?? 10 * 60_000
    this.maxBytes = options.maxBytes ?? 64 * 1024 * 1024
    this.perSpeaker = options.perSpeaker ?? 4
    this.now = options.now ?? Date.now
  }

  /** The art, or ArtUnavailable when there's none or it isn't ready in time. */
  async get(zoneId: string, path: string): Promise<Art> {
    const key = `${zoneId}\n${path}`
    const kept = this.kept.get(key)
    if (kept) {
      // Most recently used goes to the back, so it's the last to go.
      this.kept.delete(key)
      this.kept.set(key, kept)
      return kept
    }
    const missingUntil = this.missing.get(key)
    if (missingUntil !== undefined) {
      if (missingUntil > this.now()) throw new ArtUnavailable('missing')
      this.missing.delete(key)
    }
    let timer: NodeJS.Timeout | undefined
    const slow = new Promise<never>((_, reject) => {
      timer = setTimeout(() => reject(new ArtUnavailable('slow')), this.waitMs)
    })
    try {
      return await Promise.race([this.fetch(zoneId, path, key), slow])
    } finally {
      clearTimeout(timer)
    }
  }

  /** Fetch these ahead of time, without waiting; already kept or on its way is skipped. */
  warm(items: { zoneId: string; path: string }[]) {
    for (const { zoneId, path } of items) {
      const key = `${zoneId}\n${path}`
      if (this.kept.has(key) || this.inFlight.has(key)) continue
      if ((this.missing.get(key) ?? 0) > this.now()) continue
      this.fetch(zoneId, path, key).catch(() => undefined)
    }
  }

  private fetch(zoneId: string, path: string, key: string): Promise<Art> {
    const existing = this.inFlight.get(key)
    if (existing) return existing
    const work = (async () => {
      await this.slot(zoneId)
      try {
        const art = await this.driver.fetchArt(zoneId, path)
        this.keep(key, art)
        return art
      } catch (err) {
        this.missing.set(key, this.now() + this.missingForMs)
        throw err instanceof ArtUnavailable ? err : new ArtUnavailable('missing')
      } finally {
        this.release(zoneId)
        this.inFlight.delete(key)
      }
    })()
    this.inFlight.set(key, work)
    return work
  }

  private keep(key: string, art: Art) {
    this.kept.set(key, art)
    this.bytes += art.body.byteLength
    for (const [oldest, old] of this.kept) {
      if (this.bytes <= this.maxBytes) break
      this.kept.delete(oldest)
      this.bytes -= old.body.byteLength
    }
  }

  private async slot(zoneId: string) {
    const running = this.running.get(zoneId) ?? 0
    if (running < this.perSpeaker) {
      this.running.set(zoneId, running + 1)
      return
    }
    await new Promise<void>((resolve) => {
      const queue = this.waiting.get(zoneId) ?? []
      queue.push(resolve)
      this.waiting.set(zoneId, queue)
    })
  }

  private release(zoneId: string) {
    const next = this.waiting.get(zoneId)?.shift()
    // Handed straight to the next in line, so the count stays the same.
    if (next) next()
    else this.running.set(zoneId, (this.running.get(zoneId) ?? 1) - 1)
  }
}

/**
 * Answers an artwork request from the cache. Art that's on its way gets a 503
 * the browser won't keep, so the page can ask again in a moment and find it.
 */
export async function serveArt(
  cache: Pick<ArtCache, 'get'>,
  zoneId: string,
  path: string,
  reply: FastifyReply,
) {
  try {
    const art = await cache.get(zoneId, path)
    return reply
      .header('content-type', art.contentType)
      .header('x-content-type-options', 'nosniff')
      .header('cache-control', 'public, max-age=3600')
      .send(Buffer.from(art.body))
  } catch (err) {
    if (err instanceof ArtUnavailable && err.reason === 'slow') {
      return reply
        .status(503)
        .header('cache-control', 'no-store')
        .header('retry-after', '3')
        .send({ error: 'art_pending', message: 'Artwork is on its way' })
    }
    return reply.status(404).send({ error: 'not_found', message: 'Artwork unavailable' })
  }
}
