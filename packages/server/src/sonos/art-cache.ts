import { createHash } from 'node:crypto'
import { mkdirSync } from 'node:fs'
import { readdir, readFile, rm, stat, writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import type { FastifyReply } from 'fastify'
import type { SonosDriver } from './driver.js'

export type Art = { body: ArrayBuffer; contentType: string }

export type ArtCacheOptions = {
  /** Where art is kept between restarts. Memory only without it. */
  dir?: string
  /** How long a request waits for the speaker before giving up for now. */
  waitMs?: number
  /** How long "the speaker has no art for this" is believed. */
  missingForMs?: number
  /** Keep at most this much in memory, least recently used going first. */
  maxBytes?: number
  /** And at most this much on disk, oldest going first. */
  maxDiskBytes?: number
  /** At most this many fetches on one speaker at once. */
  perSpeaker?: number
  now?: () => number
}

export class ArtUnavailable extends Error {
  constructor(readonly reason: 'missing' | 'slow') {
    super(reason === 'slow' ? 'The speaker is slow to find this artwork' : 'No artwork')
  }
}

const EXTENSIONS: Record<string, string> = {
  'image/jpeg': 'jpg',
  'image/png': 'png',
  'image/webp': 'webp',
  'image/gif': 'gif',
}
const TYPES = Object.fromEntries(Object.entries(EXTENSIONS).map(([type, ext]) => [ext, type]))

type Waiter = { key: string; resolve: () => void }

/**
 * Speaker artwork, kept once fetched: in memory, and on disk across restarts.
 *
 * A speaker can take half a minute to produce art for a song from someone's
 * Apple Music library, fetching it from Apple every time it's asked, and a
 * browser has only a handful of connections to a server: a page of slow art
 * would hold up everything else, votes included. So a request waits a few
 * seconds at most while the fetch carries on and keeps what it gets, art can
 * be fetched before anyone asks, and what someone is waiting for jumps the
 * queue. Art is the same whichever speaker gives it, so it's kept by path.
 */
export class ArtCache {
  private readonly kept = new Map<string, Art>()
  private readonly missing = new Map<string, number>()
  private readonly inFlight = new Map<string, Promise<Art>>()
  private readonly running = new Map<string, number>()
  private readonly waiting = new Map<string, Waiter[]>()
  private bytes = 0
  private writes = 0
  private readonly waitMs: number
  private readonly missingForMs: number
  private readonly maxBytes: number
  private readonly maxDiskBytes: number
  private readonly perSpeaker: number
  private readonly now: () => number

  constructor(
    private readonly driver: Pick<SonosDriver, 'fetchArt'>,
    private readonly options: ArtCacheOptions = {},
  ) {
    this.waitMs = options.waitMs ?? 4000
    this.missingForMs = options.missingForMs ?? 30 * 60_000
    this.maxBytes = options.maxBytes ?? 64 * 1024 * 1024
    this.maxDiskBytes = options.maxDiskBytes ?? 512 * 1024 * 1024
    this.perSpeaker = options.perSpeaker ?? 4
    this.now = options.now ?? Date.now
    if (options.dir) mkdirSync(options.dir, { recursive: true })
  }

  /** The art, or ArtUnavailable when there's none or it isn't ready in time. */
  async get(zoneId: string, path: string): Promise<Art> {
    const known = this.known(path)
    if (known) return known
    let timer: NodeJS.Timeout | undefined
    const slow = new Promise<never>((_, reject) => {
      timer = setTimeout(() => reject(new ArtUnavailable('slow')), this.waitMs)
    })
    try {
      return await Promise.race([this.fetch(zoneId, path, { urgent: true }), slow])
    } finally {
      clearTimeout(timer)
    }
  }

  /** Fetch these ahead of time, in order, without waiting; what's already kept is skipped. */
  warm(items: { zoneId: string; path: string }[]) {
    for (const { zoneId, path } of items) {
      if (this.kept.has(path) || this.inFlight.has(path)) continue
      if ((this.missing.get(path) ?? 0) > this.now()) continue
      this.fetch(zoneId, path, { urgent: false }).catch(() => undefined)
    }
  }

  /** From memory, or "missing" when the speaker said so lately; null to go and look. */
  private known(path: string): Art | null {
    const kept = this.kept.get(path)
    if (kept) {
      // Most recently used goes to the back, so it's the last to go.
      this.kept.delete(path)
      this.kept.set(path, kept)
      return kept
    }
    const missingUntil = this.missing.get(path)
    if (missingUntil !== undefined) {
      if (missingUntil > this.now()) throw new ArtUnavailable('missing')
      this.missing.delete(path)
    }
    return null
  }

  private fetch(zoneId: string, path: string, { urgent }: { urgent: boolean }): Promise<Art> {
    const existing = this.inFlight.get(path)
    if (existing) {
      if (urgent) this.promote(zoneId, path)
      return existing
    }
    const work = (async () => {
      const onDisk = await this.readDisk(path)
      if (onDisk) {
        this.remember(path, onDisk)
        return onDisk
      }
      await this.slot(zoneId, path, urgent)
      try {
        const art = await this.driver.fetchArt(zoneId, path)
        this.remember(path, art)
        void this.writeDisk(path, art)
        return art
      } catch (err) {
        this.missing.set(path, this.now() + this.missingForMs)
        throw err instanceof ArtUnavailable ? err : new ArtUnavailable('missing')
      } finally {
        this.release(zoneId)
      }
    })().finally(() => this.inFlight.delete(path))
    this.inFlight.set(path, work)
    return work
  }

  private remember(path: string, art: Art) {
    this.kept.set(path, art)
    this.bytes += art.body.byteLength
    for (const [oldest, old] of this.kept) {
      if (this.bytes <= this.maxBytes) break
      this.kept.delete(oldest)
      this.bytes -= old.body.byteLength
    }
  }

  // --- disk -----------------------------------------------------------------

  private fileFor(path: string): string | null {
    if (!this.options.dir) return null
    return join(this.options.dir, createHash('sha256').update(path).digest('hex'))
  }

  private async readDisk(path: string): Promise<Art | null> {
    const base = this.fileFor(path)
    if (!base) return null
    for (const [ext, contentType] of Object.entries(TYPES)) {
      try {
        const data = await readFile(`${base}.${ext}`)
        return { body: new Uint8Array(data).buffer, contentType }
      } catch {
        // Not kept as this type.
      }
    }
    return null
  }

  private async writeDisk(path: string, art: Art) {
    const base = this.fileFor(path)
    const ext = EXTENSIONS[art.contentType.split(';')[0]?.trim() ?? '']
    if (!base || !ext || !this.options.dir) return
    try {
      await writeFile(`${base}.${ext}`, new Uint8Array(art.body))
      if (++this.writes % 50 === 0) await this.trimDisk(this.options.dir)
    } catch {
      // A full or read-only disk only costs speed.
    }
  }

  private async trimDisk(dir: string) {
    const files = await Promise.all(
      (await readdir(dir)).map(async (name) => {
        const info = await stat(join(dir, name))
        return { file: join(dir, name), size: info.size, used: info.mtimeMs }
      }),
    )
    let total = files.reduce((sum, file) => sum + file.size, 0)
    for (const file of files.sort((a, b) => a.used - b.used)) {
      if (total <= this.maxDiskBytes) break
      await rm(file.file, { force: true })
      total -= file.size
    }
  }

  // --- one speaker at a time ------------------------------------------------

  private async slot(zoneId: string, key: string, urgent: boolean) {
    const running = this.running.get(zoneId) ?? 0
    if (running < this.perSpeaker) {
      this.running.set(zoneId, running + 1)
      return
    }
    await new Promise<void>((resolve) => {
      const queue = this.waiting.get(zoneId) ?? []
      if (urgent) queue.unshift({ key, resolve })
      else queue.push({ key, resolve })
      this.waiting.set(zoneId, queue)
    })
  }

  /** Someone's waiting for art that's queued to be fetched ahead: fetch it next. */
  private promote(zoneId: string, key: string) {
    const queue = this.waiting.get(zoneId)
    const index = queue?.findIndex((waiter) => waiter.key === key) ?? -1
    if (!queue || index <= 0) return
    const [waiter] = queue.splice(index, 1)
    if (waiter) queue.unshift(waiter)
  }

  private release(zoneId: string) {
    const next = this.waiting.get(zoneId)?.shift()
    // Handed straight to the next in line, so the count stays the same.
    if (next) next.resolve()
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
      .header('cache-control', 'public, max-age=2592000')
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
