/**
 * Apple's public iTunes Search API, which needs no key: guests search the
 * Apple Music catalogue through it, and a song's `trackId` is the same
 * catalogue id Sonos plays.
 *
 * Apple limits it to roughly twenty requests a minute per address, and every
 * guest's search comes from this server's address, so results are cached and
 * the routes rate-limit each guest.
 */

export type CatalogSong = {
  appleMusicId: string
  title: string
  artist: string
  album: string | null
  artUrl: string | null
  durationSeconds: number | null
  explicit: boolean
}

type ITunesResult = {
  wrapperType?: string
  kind?: string
  trackId?: number
  trackName?: string
  artistName?: string
  collectionName?: string
  artworkUrl100?: string
  trackTimeMillis?: number
  trackExplicitness?: string
}

const CACHE_TTL_MS = 10 * 60_000
const CACHE_LIMIT = 300

/** Apple's lookup takes many ids at once; this many keeps the URL a sensible length. */
const LOOKUP_BATCH = 50

export type FetchLike = (url: string, init?: { signal?: AbortSignal }) => Promise<Response>

export class ITunesCatalog {
  private readonly cache = new Map<string, { at: number; songs: CatalogSong[] }>()
  private readonly songs = new Map<string, CatalogSong>()
  private readonly unknown = new Set<string>()

  constructor(
    private readonly options: { country: string; fetch?: FetchLike; now?: () => number } = {
      country: 'us',
    },
  ) {}

  private now() {
    return (this.options.now ?? Date.now)()
  }

  async search(term: string): Promise<CatalogSong[]> {
    const key = term.trim().toLowerCase()
    if (!key) return []
    const hit = this.cache.get(key)
    if (hit && this.now() - hit.at < CACHE_TTL_MS) return hit.songs

    const url = new URL('https://itunes.apple.com/search')
    url.searchParams.set('term', key)
    url.searchParams.set('media', 'music')
    url.searchParams.set('entity', 'song')
    url.searchParams.set('limit', '25')
    url.searchParams.set('country', this.options.country)
    const songs = await this.request(url)

    if (this.cache.size >= CACHE_LIMIT) {
      const oldest = this.cache.keys().next().value
      if (oldest !== undefined) this.cache.delete(oldest)
    }
    this.cache.set(key, { at: this.now(), songs })
    return songs
  }

  /** One song by catalogue id: from an earlier search if possible, otherwise asked for. */
  async song(appleMusicId: string): Promise<CatalogSong | null> {
    const known = this.songs.get(appleMusicId)
    if (known) return known
    const url = new URL('https://itunes.apple.com/lookup')
    url.searchParams.set('id', appleMusicId)
    url.searchParams.set('country', this.options.country)
    const [song] = await this.request(url)
    return song ?? null
  }

  /**
   * Several songs by catalogue id, asked for in as few requests as possible.
   * Ids Apple doesn't know are remembered, so they aren't asked about again.
   */
  async songsById(ids: string[]): Promise<Map<string, CatalogSong>> {
    const wanted = [...new Set(ids)].filter((id) => !this.unknown.has(id))
    const missing = wanted.filter((id) => !this.songs.has(id))
    for (let start = 0; start < missing.length; start += LOOKUP_BATCH) {
      const batch = missing.slice(start, start + LOOKUP_BATCH)
      const url = new URL('https://itunes.apple.com/lookup')
      url.searchParams.set('id', batch.join(','))
      url.searchParams.set('country', this.options.country)
      const found = new Set((await this.request(url)).map((song) => song.appleMusicId))
      for (const id of batch) if (!found.has(id)) this.unknown.add(id)
    }
    const result = new Map<string, CatalogSong>()
    for (const id of wanted) {
      const song = this.songs.get(id)
      if (song) result.set(id, song)
    }
    return result
  }

  private async request(url: URL): Promise<CatalogSong[]> {
    const fetcher = this.options.fetch ?? fetch
    const response = await fetcher(url.toString(), { signal: AbortSignal.timeout(8000) })
    if (!response.ok) throw new Error(`Apple Music search answered ${response.status}`)
    const body = (await response.json()) as { results?: ITunesResult[] }
    const songs = (body.results ?? []).flatMap((result) => {
      const song = toSong(result)
      return song ? [song] : []
    })
    for (const song of songs) this.songs.set(song.appleMusicId, song)
    if (this.songs.size > CACHE_LIMIT * 25) this.songs.clear()
    return songs
  }
}

function toSong(result: ITunesResult): CatalogSong | null {
  if (result.wrapperType !== 'track' || result.kind !== 'song') return null
  if (!result.trackId || !result.trackName || !result.artistName) return null
  return {
    appleMusicId: String(result.trackId),
    title: result.trackName,
    artist: result.artistName,
    album: result.collectionName ?? null,
    // The 100px thumbnail's URL names its size; any size up to the original can be asked for.
    artUrl: result.artworkUrl100?.replace(/\/\d+x\d+bb\./, '/600x600bb.') ?? null,
    durationSeconds: result.trackTimeMillis ? Math.round(result.trackTimeMillis / 1000) : null,
    explicit: result.trackExplicitness === 'explicit',
  }
}

/** A token bucket per key: `limit` actions, refilled evenly over `perMs`. */
export class RateLimiter {
  private readonly buckets = new Map<string, { tokens: number; at: number }>()

  constructor(
    private readonly limit: number,
    private readonly perMs: number,
    private readonly now: () => number = Date.now,
  ) {}

  take(key: string): boolean {
    const now = this.now()
    const bucket = this.buckets.get(key) ?? { tokens: this.limit, at: now }
    const refilled = Math.min(
      this.limit,
      bucket.tokens + ((now - bucket.at) / this.perMs) * this.limit,
    )
    if (refilled < 1) {
      this.buckets.set(key, { tokens: refilled, at: now })
      return false
    }
    this.buckets.set(key, { tokens: refilled - 1, at: now })
    if (this.buckets.size > 5000) this.buckets.clear()
    return true
  }
}
