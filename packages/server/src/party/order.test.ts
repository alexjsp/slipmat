import { describe, expect, it } from 'vitest'
import { trackIdentity } from '../sonos/uris.js'
import { type PartyEntry, type PartyVote, planMoves, rankUpcoming, reconcile } from './order.js'

function entry(id: string, baseOrder: number, uri = `x-file:${id}`): PartyEntry {
  return {
    id,
    uri,
    title: id,
    artist: null,
    album: null,
    artUrl: null,
    durationSeconds: 200,
    baseOrder,
    addedBy: null,
  }
}

const vote = (trackId: string, deviceId: string, at: number): PartyVote => ({
  trackId,
  deviceId,
  at,
})

/** Apply moves the way the speaker does, to check a plan really lands where it says. */
function applyMoves(order: string[], moves: { from: number; insertBefore: number }[]) {
  const result = [...order]
  for (const { from, insertBefore } of moves) {
    const [item] = result.splice(from - 1, 1)
    result.splice(insertBefore > from ? insertBefore - 2 : insertBefore - 1, 0, item!)
  }
  return result
}

describe('rankUpcoming', () => {
  const entries = ['a', 'b', 'c', 'd', 'e'].map((id, i) => entry(id, i))

  it('keeps base order with no votes', () => {
    expect(rankUpcoming(entries, []).map((e) => e.id)).toEqual(['a', 'b', 'c', 'd', 'e'])
  })

  it('puts most votes first, then the unvoted in base order', () => {
    const votes = [vote('d', 'x', 1), vote('d', 'y', 2), vote('b', 'x', 3)]
    expect(rankUpcoming(entries, votes).map((e) => e.id)).toEqual(['d', 'b', 'a', 'c', 'e'])
  })

  it('breaks ties by who reached the count first', () => {
    const votes = [vote('e', 'x', 1), vote('c', 'x', 2)]
    expect(rankUpcoming(entries, votes).map((e) => e.id)).toEqual(['e', 'c', 'a', 'b', 'd'])
  })

  it('judges a tie by when each track reached its current count', () => {
    // c got two votes long ago and lost one; e got both of its votes recently.
    const votes = [vote('c', 'x', 1), vote('e', 'x', 5), vote('e', 'y', 6), vote('c', 'z', 7)]
    expect(
      rankUpcoming(entries, votes)
        .map((e) => e.id)
        .slice(0, 2),
    ).toEqual(['e', 'c'])
  })
})

describe('reconcile', () => {
  let next = 100
  const options = (queue: string[], entries: PartyEntry[], physical: string[]) => ({
    queue: queue.map((uri) => ({
      uri,
      title: null,
      artist: null,
      album: null,
      artUrl: null,
      durationSeconds: null,
    })),
    entries,
    physical,
    identity: trackIdentity,
    newId: () => `new${next}`,
    nextBaseOrder: () => next++,
  })

  it('matches tracks by identity even when Sonos rewrites the URI', () => {
    const guest = entry('g', 5, 'x-sonos-http:song%3a123.mp4?sid=204&flags=8232&sn=2')
    const result = reconcile(
      options(['x-sonosapi-hls-static:song%3a123?sid=204&flags=8232&sn=1'], [guest], ['g']),
    )
    expect(result.physical).toEqual(['g'])
    expect(result.entries[0]?.uri).toBe('x-sonosapi-hls-static:song%3a123?sid=204&flags=8232&sn=1')
    expect(result.removed).toEqual([])
  })

  it('adds new tracks unvoted at the back and drops the ones that left', () => {
    const a = entry('a', 0)
    const b = entry('b', 1)
    const result = reconcile(options(['x-file:a', 'x-file:z'], [a, b], ['a', 'b']))
    expect(result.removed).toEqual(['b'])
    expect(result.physical[0]).toBe('a')
    expect(result.entries[1]?.baseOrder).toBeGreaterThan(1)
    expect(result.entries[1]?.addedBy).toBeNull()
  })

  it('keeps two copies of a song apart by where they stood', () => {
    const first = entry('first', 0, 'x-file:same')
    const second = entry('second', 1, 'x-file:same')
    const result = reconcile(
      options(['x-file:same', 'x-file:other', 'x-file:same'], [first, second], ['second', 'first']),
    )
    expect(result.physical[0]).toBe('second')
    expect(result.physical[2]).toBe('first')
  })
})

describe('planMoves', () => {
  it('does nothing when the queue is already in order', () => {
    const plan = planMoves({
      physical: ['p', 'cur', 'a', 'b'],
      currentId: 'cur',
      wanted: ['a', 'b'],
      window: 10,
    })
    expect(plan.moves).toEqual([])
  })

  it('brings a voted track up behind the current one in one move', () => {
    const physical = ['cur', 'a', 'b', 'c', 'd']
    const plan = planMoves({ physical, currentId: 'cur', wanted: ['d', 'a', 'b', 'c'], window: 10 })
    expect(plan.moves).toEqual([{ from: 5, insertBefore: 2 }])
    expect(applyMoves(physical, plan.moves)).toEqual(['cur', 'd', 'a', 'b', 'c'])
  })

  it('moves played tracks from in front of the current one to play again', () => {
    const physical = ['old1', 'old2', 'cur', 'a']
    const wanted = ['a', 'old1', 'old2']
    const plan = planMoves({ physical, currentId: 'cur', wanted, window: 10 })
    const result = applyMoves(physical, plan.moves)
    expect(result).toEqual(plan.physical)
    expect(result.slice(result.indexOf('cur') + 1)).toEqual(['a', 'old1', 'old2'])
  })

  it('only arranges the window', () => {
    const physical = ['cur', 'a', 'b', 'c', 'd', 'e']
    const plan = planMoves({
      physical,
      currentId: 'cur',
      wanted: ['e', 'd', 'c', 'b', 'a'],
      window: 2,
    })
    expect(plan.moves).toHaveLength(2)
    expect(applyMoves(physical, plan.moves).slice(0, 3)).toEqual(['cur', 'e', 'd'])
  })

  it('lands every arrangement exactly where planned', () => {
    // A brute check over random queues, votes and current positions.
    let seed = 7
    const random = () => {
      seed = (seed * 16807) % 2147483647
      return seed / 2147483647
    }
    for (let round = 0; round < 200; round++) {
      const ids = Array.from({ length: 2 + Math.floor(random() * 12) }, (_, i) => `t${i}`)
      const physical = [...ids].sort(() => random() - 0.5)
      const currentId = physical[Math.floor(random() * physical.length)]!
      const wanted = ids.filter((id) => id !== currentId).sort(() => random() - 0.5)
      const window = 1 + Math.floor(random() * 15)
      const plan = planMoves({ physical, currentId, wanted, window })
      const result = applyMoves(physical, plan.moves)
      expect(result).toEqual(plan.physical)
      const after = result.slice(result.indexOf(currentId) + 1)
      const arranged = Math.min(window, wanted.length)
      expect(after.slice(0, arranged)).toEqual(wanted.slice(0, arranged))
    }
  })
})
