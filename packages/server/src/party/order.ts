/**
 * The arithmetic of a party queue, kept free of speakers and timers so it can be
 * tested exhaustively.
 *
 * A party keeps its own list of tracks (`PartyEntry`), each matched to a slot in
 * the real Sonos queue. Votes decide the order of what's still to come; the
 * speaker's queue is then nudged, one move at a time, until the tracks right
 * after the current one are in that order.
 */

export type PartyEntry = {
  id: string
  /** As the speaker's queue reports it now (Sonos rewrites URIs once it resolves them). */
  uri: string
  title: string | null
  artist: string | null
  album: string | null
  /** The speaker's own art URL, or an Apple Music CDN URL for a guest's song. */
  artUrl: string | null
  durationSeconds: number | null
  /**
   * Apple's artwork for the song, looked up by catalogue id: quicker than the
   * speaker's, and there when the speaker has none. Null when looked up and
   * not found; absent until looked up.
   */
  appleArtUrl?: string | null
  /**
   * Place among the unvoted tracks. A track that has played is given the next
   * free number, so it rejoins behind everything else in the order songs played.
   */
  baseOrder: number
  /** Device that added it from search; null for the preset's own songs. */
  addedBy: string | null
}

export type PartyVote = { trackId: string; deviceId: string; at: number }

type Tally = { count: number; reachedAt: number }

function tally(votes: PartyVote[]): Map<string, Tally> {
  const tallies = new Map<string, Tally>()
  for (const vote of votes) {
    const current = tallies.get(vote.trackId) ?? { count: 0, reachedAt: 0 }
    tallies.set(vote.trackId, {
      count: current.count + 1,
      // With the votes it holds now, a track reached its count when the last
      // of them arrived.
      reachedAt: Math.max(current.reachedAt, vote.at),
    })
  }
  return tallies
}

/**
 * What's to come, in play order: most votes first, ties going to whichever
 * reached its count first, then the unvoted tracks in their base order.
 */
export function rankUpcoming(entries: PartyEntry[], votes: PartyVote[]): PartyEntry[] {
  const tallies = tally(votes)
  return [...entries].sort((a, b) => {
    const ta = tallies.get(a.id)
    const tb = tallies.get(b.id)
    const ca = ta?.count ?? 0
    const cb = tb?.count ?? 0
    if (ca !== cb) return cb - ca
    if (ca > 0 && ta!.reachedAt !== tb!.reachedAt) return ta!.reachedAt - tb!.reachedAt
    return a.baseOrder - b.baseOrder
  })
}

export function voteCount(votes: PartyVote[], trackId: string): number {
  return votes.filter((vote) => vote.trackId === trackId).length
}

export type QueueItem = {
  uri: string
  title: string | null
  artist: string | null
  album: string | null
  artUrl: string | null
  durationSeconds: number | null
}

export type Reconciled = {
  /** Entry ids in the speaker's queue order. */
  physical: string[]
  entries: PartyEntry[]
  /** Entries that left the queue; their votes go with them. */
  removed: string[]
}

/**
 * Match the speaker's queue against the party's entries.
 *
 * Tracks are matched by identity (see `trackIdentity`), copies of the same song
 * in the order they last stood. Anything new — added from the Sonos app, say —
 * becomes an unvoted entry behind the rest; anything gone is dropped.
 */
export function reconcile(options: {
  queue: QueueItem[]
  entries: PartyEntry[]
  /** Last known physical order, which decides which copy of a duplicate is which. */
  physical: string[]
  identity: (uri: string) => string | null
  newId: () => string
  nextBaseOrder: () => number
}): Reconciled {
  const { queue, identity } = options
  const byId = new Map(options.entries.map((entry) => [entry.id, entry]))
  const ordered = [
    ...options.physical.map((id) => byId.get(id)).filter((entry) => entry !== undefined),
    ...options.entries.filter((entry) => !options.physical.includes(entry.id)),
  ]
  const unmatched = new Map<string, PartyEntry[]>()
  for (const entry of ordered) {
    const key = identity(entry.uri) ?? entry.uri
    unmatched.set(key, [...(unmatched.get(key) ?? []), entry])
  }

  const physical: string[] = []
  const entries: PartyEntry[] = []
  for (const item of queue) {
    const key = identity(item.uri) ?? item.uri
    const match = unmatched.get(key)?.shift()
    if (match) {
      // The queue's own reading is the freshest: Sonos fills in titles and
      // rewrites URIs once it has resolved a track.
      // A guest's song keeps the catalogue's details it was added with.
      const prefer = <T>(ours: T | null, theirs: T | null) =>
        match.addedBy ? (ours ?? theirs) : (theirs ?? ours)
      const updated = {
        ...match,
        uri: item.uri,
        title: prefer(match.title, item.title),
        artist: prefer(match.artist, item.artist),
        album: prefer(match.album, item.album),
        artUrl: prefer(match.artUrl, item.artUrl),
        durationSeconds: prefer(match.durationSeconds, item.durationSeconds),
      }
      physical.push(updated.id)
      entries.push(updated)
    } else {
      const entry: PartyEntry = {
        id: options.newId(),
        ...item,
        baseOrder: options.nextBaseOrder(),
        addedBy: null,
      }
      physical.push(entry.id)
      entries.push(entry)
    }
  }
  const kept = new Set(physical)
  const removed = options.entries.filter((entry) => !kept.has(entry.id)).map((entry) => entry.id)
  return { physical, entries, removed }
}

/** One `moveQueueTrack` call: 1-based positions in the queue as it stands before the move. */
export type QueueMove = { from: number; insertBefore: number }

/**
 * The moves that put `wanted` immediately after `currentId`, in order.
 *
 * Only the first `window` tracks are arranged: a two-thousand-song party
 * doesn't need its whole tail sorted every time someone votes, just the part
 * that will play soon, and each move is a call to the speaker. A wanted track
 * sitting before the current one (one that has played) is brought forward past
 * it, which is how played songs come round again.
 */
export function planMoves(options: {
  physical: string[]
  currentId: string | null
  wanted: string[]
  window: number
}): { moves: QueueMove[]; physical: string[] } {
  const order = [...options.physical]
  const moves: QueueMove[] = []
  const current = options.currentId === null ? -1 : order.indexOf(options.currentId)
  if (options.currentId !== null && current === -1) return { moves, physical: order }

  const wanted = options.wanted.filter((id) => id !== options.currentId && order.includes(id))
  const count = Math.min(options.window, wanted.length)
  for (let k = 0; k < count; k++) {
    const c = options.currentId === null ? -1 : order.indexOf(options.currentId)
    const target = c + 1 + k
    const id = wanted[k]!
    if (order[target] === id) continue
    const from = order.indexOf(id)
    // Inserting before the 1-based slot `target + 1`. When the track comes from
    // in front of the current one, taking it out shifts everything left by
    // one, which lands it exactly in the slot after its predecessor.
    moves.push({ from: from + 1, insertBefore: target + 1 })
    order.splice(from, 1)
    order.splice(from < target ? target - 1 : target, 0, id)
  }
  return { moves, physical: order }
}
