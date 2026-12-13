import type { Preset } from '@slipmat/shared'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { createLogger } from '../logger.js'
import { FakeSonosDriver } from '../sonos/fake-driver.js'
import { SystemStateStore } from '../state/store.js'
import { catalogueIdOf, PartyEngine, sameSong } from './engine.js'
import type { CatalogSong } from './itunes.js'

// Everything here runs against the fake household.
const KITCHEN = 'RINCON_KITCHEN01400'
const logger = createLogger({ logLevel: 'error' })

const song = (n: number) => `x-sonos-http:song%3a${n}.mp4?sid=204&flags=8232&sn=2`

function preset(overrides: Partial<Preset> = {}): Preset {
  return {
    id: 'party-preset',
    name: 'Party',
    icon: null,
    color: null,
    zones: [{ zoneId: KITCHEN, zoneName: 'Kitchen', volume: 20, isCoordinator: true }],
    sources: [],
    ruleSources: [],
    shuffle: false,
    repeatAll: true,
    dedupe: true,
    pauseOthers: false,
    crossfade: false,
    shrink: null,
    homekitEnabled: false,
    partyMode: true,
    partyHideExplicit: false,
    webhookToken: 't',
    position: 0,
    createdAt: new Date(0).toISOString(),
    updatedAt: new Date(0).toISOString(),
    ...overrides,
  }
}

function catalogSong(id: number, overrides: Partial<CatalogSong> = {}): CatalogSong {
  return {
    appleMusicId: String(id),
    title: `Song ${id}`,
    artist: 'Someone',
    album: null,
    artUrl: `https://is1-ssl.mzstatic.com/${id}/600x600bb.jpg`,
    durationSeconds: 180,
    explicit: false,
    ...overrides,
  }
}

/** Timers at zero still need a turn of the event loop to fire. */
const tick = () => new Promise((resolve) => setTimeout(resolve, 5))

describe('PartyEngine', () => {
  let driver: FakeSonosDriver
  let store: SystemStateStore
  let saved: Map<string, string>
  let blocklist: import('@slipmat/shared').BlockRule[]
  let engine: PartyEngine

  const makeEngine = () =>
    new PartyEngine({
      driver,
      store,
      settings: { get: (key) => saved.get(key), set: (key, value) => saved.set(key, value) },
      blocklist: () => blocklist,
      logger,
      debounceMs: 0,
      maxWaitMs: 0,
      pollMs: 60_000,
    })

  /** Titles in the speaker's queue order. */
  const speakerQueue = async () =>
    (await driver.getQueue(KITCHEN)).map((item) => item.uri?.match(/song%3a(\d+)/)?.[1])

  const upcoming = (device = 'guest-one') =>
    engine.view(device, false).party?.upcoming.map((track) => track.title) ?? []

  const idOf = (title: string) =>
    engine.view('x', false).party?.upcoming.find((track) => track.title === title)?.id ?? ''

  beforeEach(async () => {
    driver = new FakeSonosDriver()
    await driver.start()
    store = new SystemStateStore(driver)
    saved = new Map()
    blocklist = []
    await driver.addUrisToQueue(
      KITCHEN,
      [1, 2, 3, 4, 5].map((n) => ({ uri: song(n) })),
    )
    await driver.setPlayMode(KITCHEN, 'REPEAT_ALL')
    await driver.setTransportToQueue(KITCHEN)
    await driver.play(KITCHEN)
    // The fake's queue rows carry the URI as their title; name them after the song.
    for (const item of await driver.getQueue(KITCHEN)) {
      item.title = `Song ${item.uri?.match(/song%3a(\d+)/)?.[1]}`
    }
    engine = makeEngine()
    engine.start()
    engine.begin(preset(), KITCHEN)
    engine.queueFilled('party-preset')
    await engine.idle()
  })

  afterEach(() => {
    engine.stop()
    store.close()
  })

  it('starts from the queue as the preset left it', () => {
    const view = engine.view('guest-one', false).party
    expect(view?.current?.title).toBe('Song 1')
    expect(upcoming()).toEqual(['Song 2', 'Song 3', 'Song 4', 'Song 5'])
    expect(view?.canAdd).toBe(true)
  })

  it('moves a voted song up at once, and on the speaker once voting settles', async () => {
    engine.toggleVote('guest-one', idOf('Song 4'))
    expect(upcoming()).toEqual(['Song 4', 'Song 2', 'Song 3', 'Song 5'])
    expect(engine.view('guest-one', false).party?.upcoming[0]).toMatchObject({
      votes: 1,
      votedByMe: true,
    })
    expect(engine.view('guest-two', false).party?.upcoming[0]?.votedByMe).toBe(false)

    await tick()
    await engine.idle()
    expect(await speakerQueue()).toEqual(['1', '4', '2', '3', '5'])
  })

  it('takes a vote back on a second tap', async () => {
    const id = idOf('Song 4')
    expect(engine.toggleVote('guest-one', id)).toBe(true)
    expect(engine.toggleVote('guest-one', id)).toBe(false)
    expect(upcoming()).toEqual(['Song 2', 'Song 3', 'Song 4', 'Song 5'])
  })

  it('orders equal votes by which got there first', () => {
    engine.toggleVote('guest-one', idOf('Song 5'))
    engine.toggleVote('guest-two', idOf('Song 3'))
    engine.toggleVote('guest-three', idOf('Song 3'))
    engine.toggleVote('guest-three', idOf('Song 5'))
    // Both have two votes; Song 3 reached two first.
    expect(upcoming().slice(0, 2)).toEqual(['Song 3', 'Song 5'])
  })

  it('spends votes when a song plays and sends it round to the back', async () => {
    engine.toggleVote('guest-one', idOf('Song 3'))
    await tick()
    await engine.idle()

    driver.finishTrack(KITCHEN)
    store.refresh()
    await tick()
    await engine.idle()

    const view = engine.view('guest-one', false).party
    expect(view?.current).toMatchObject({ title: 'Song 3', votes: 0 })
    expect(view?.played.map((track) => track.title)).toEqual(['Song 1'])
    expect(upcoming()).toEqual(['Song 2', 'Song 4', 'Song 5', 'Song 1'])
  })

  it('keeps track of the playing song while the speaker reports a stale position', async () => {
    // Play on to Song 3. Played songs go round to the back as each one ends,
    // which moves them from in front of the playing song to behind it.
    for (let i = 0; i < 2; i++) {
      driver.finishTrack(KITCHEN)
      store.refresh()
      await tick()
      await engine.idle()
    }
    engine.toggleVote('guest-one', idOf('Song 1'))
    await tick()
    await engine.idle()
    expect(await speakerQueue()).toEqual(['3', '1', '4', '5', '2'])

    // A moment after a rearrangement the speaker can still report an old
    // position, here Song 1's, while Song 3 plays on.
    driver.reportQueueTrackNumber(KITCHEN, 2)
    await engine.refresh()
    const view = engine.view('guest-one', false).party
    expect(view?.current?.title).toBe('Song 3')
    expect(view?.played.map((track) => track.title)).toEqual(['Song 1', 'Song 2'])
  })

  it('adds a searched song with a vote from whoever added it', async () => {
    await engine.add('guest-one', catalogSong(99))
    const first = engine.view('guest-one', false).party?.upcoming[0]
    expect(first).toMatchObject({ title: 'Song 99', votes: 1, votedByMe: true, addedByGuest: true })
    expect(first?.artUrl).toContain('mzstatic.com')
    // Queued with the household's own Apple Music account, and moved up next.
    const queue = await driver.getQueue(KITCHEN)
    expect(queue[1]?.uri).toBe(song(99))
  })

  it('counts adding a song that is already coming up as a vote for it', async () => {
    const id = await engine.add('guest-one', catalogSong(4))
    expect(id).toBe(idOf('Song 4'))
    expect(await driver.getQueue(KITCHEN)).toHaveLength(5)
    expect(upcoming()[0]).toBe('Song 4')
  })

  it('refuses blocked and, when switched off, explicit songs', async () => {
    blocklist = [{ field: 'artist', match: 'is', pattern: 'Someone', enabled: true }]
    await expect(engine.add('guest-one', catalogSong(99))).rejects.toThrow("can't be played")

    blocklist = []
    engine.end('test')
    engine.begin(preset({ partyHideExplicit: true }), KITCHEN)
    await engine.idle()
    await expect(engine.add('guest-one', catalogSong(98, { explicit: true }))).rejects.toThrow(
      'Explicit',
    )
  })

  it('takes in tracks added and removed elsewhere', async () => {
    engine.toggleVote('guest-one', idOf('Song 3'))
    await driver.removeTrackFromQueue(KITCHEN, 3)
    await driver.addUrisToQueue(KITCHEN, [{ uri: song(7) }])
    await engine.refresh()
    expect(upcoming()).toEqual(['Song 2', 'Song 4', 'Song 5', song(7)])
  })

  it('says how long the playing song is, and how far through it is', async () => {
    driver.setTrackDuration(KITCHEN, 200)
    driver.setPosition(KITCHEN, 42)
    store.refresh()
    await engine.refresh()
    const view = engine.view('guest-one', false).party
    expect(view?.current).toMatchObject({ title: 'Song 1', durationSeconds: 200 })
    expect(view?.positionSeconds).toBe(42)
  })

  it('fixes the next song in the last seconds of the current one', async () => {
    driver.setTrackDuration(KITCHEN, 180)
    driver.setPosition(KITCHEN, 179)
    engine.toggleVote('guest-one', idOf('Song 5'))
    const view = engine.view('guest-one', false).party
    expect(view?.upcoming[0]).toMatchObject({ title: 'Song 2', locked: true })
    expect(view?.upcoming[1]?.title).toBe('Song 5')
    expect(() => engine.toggleVote('guest-two', idOf('Song 2'))).toThrow('up next already')

    await tick()
    await engine.idle()
    expect((await speakerQueue()).slice(0, 3)).toEqual(['1', '2', '5'])
  })

  it('leaves the queue alone while the activation is still filling it', async () => {
    engine.end('test')
    engine.begin(preset(), KITCHEN)
    await engine.idle()
    engine.toggleVote('guest-one', idOf('Song 5'))
    await tick()
    await engine.idle()
    expect(await speakerQueue()).toEqual(['1', '2', '3', '4', '5'])

    engine.queueFilled('party-preset')
    await engine.idle()
    expect(await speakerQueue()).toEqual(['1', '5', '2', '3', '4'])
  })

  it('lets the host remove a song', async () => {
    await engine.remove(idOf('Song 3'))
    expect(upcoming()).toEqual(['Song 2', 'Song 4', 'Song 5'])
    expect(await speakerQueue()).toEqual(['1', '2', '4', '5'])
  })

  it('ends when something else plays on its speakers', async () => {
    await driver.setTransportUri(KITCHEN, 'x-rincon-mp3radio://radio.example/stream')
    store.refresh()
    expect(engine.active).toBe(false)
  })

  it('ends when another preset takes over its speakers, and tells whoever is watching', () => {
    let changes = 0
    engine.on('change', () => changes++)
    engine.replacing(['RINCON_OFFICE01400'])
    expect(engine.active).toBe(true)
    engine.replacing([KITCHEN])
    expect(engine.active).toBe(false)
    expect(changes).toBe(1)
  })

  it('joins a queue that’s already playing, carrying on from where it was', async () => {
    engine.end('test')
    await driver.setPlayMode(KITCHEN, 'SHUFFLE')
    await driver.seekToTrack(KITCHEN, 3)
    store.refresh()
    const before = driver.calls.length

    await engine.adopt(KITCHEN, { hideExplicit: false, shuffle: false })

    const view = engine.view('guest-one', false).party
    expect(view?.current?.title).toBe('Song 3')
    expect(view?.presetId).toBeNull()
    // What's been heard goes round to the back; the rest keeps its order.
    expect(upcoming()).toEqual(['Song 4', 'Song 5', 'Song 1', 'Song 2'])
    expect(await speakerQueue()).toEqual(['3', '4', '5', '1', '2'])
    expect(driver.playModeOf(KITCHEN)).toBe('REPEAT_ALL')
    // The song plays on: nothing started, stopped or skipped it.
    expect(engine.view('guest-one', false).party?.current?.title).toBe('Song 3')
    const since = driver.calls.slice(before).map((call) => call.method)
    expect(since).not.toContain('play')
    expect(since).not.toContain('pause')
    expect(since).not.toContain('clearQueue')
    expect(since).not.toContain('seekToTrack')

    engine.toggleVote('guest-one', idOf('Song 1'))
    await tick()
    await engine.idle()
    expect(await speakerQueue()).toEqual(['3', '1', '4', '5', '2'])
  })

  it('shuffles every song but the playing one when joining a queue shuffled', async () => {
    engine.end('test')
    engine.stop()
    const draws = [0.9, 0.1, 0.5, 0.3, 0.7]
    engine = new PartyEngine({
      driver,
      store,
      settings: { get: (key) => saved.get(key), set: (key, value) => saved.set(key, value) },
      blocklist: () => blocklist,
      logger,
      debounceMs: 0,
      maxWaitMs: 0,
      pollMs: 60_000,
      random: () => draws.shift() ?? 0.99,
    })
    engine.start()
    await driver.seekToTrack(KITCHEN, 3)
    store.refresh()

    await engine.adopt(KITCHEN, { hideExplicit: false, shuffle: true })

    expect(engine.view('guest-one', false).party?.current?.title).toBe('Song 3')
    // Songs 1 and 2 came before the playing one, and are mixed in with the rest.
    expect(upcoming()).toEqual(['Song 2', 'Song 4', 'Song 5', 'Song 1'])
    expect(await speakerQueue()).toEqual(['3', '2', '4', '5', '1'])
  })

  it('only joins a queue, and only when no party is on', async () => {
    await expect(engine.adopt(KITCHEN, { hideExplicit: false, shuffle: false })).rejects.toThrow(
      /already a party/,
    )
    engine.end('test')
    await driver.setTransportUri(KITCHEN, 'x-rincon-mp3radio://radio.example/stream')
    store.refresh()
    await expect(engine.adopt(KITCHEN, { hideExplicit: false, shuffle: false })).rejects.toThrow(
      /playing from the queue/,
    )
    expect(engine.active).toBe(false)
  })

  it('shows Apple’s artwork for catalogue songs, and the speaker’s for the rest', async () => {
    engine.stop()
    const asked: string[][] = []
    engine = new PartyEngine({
      driver,
      store,
      settings: { get: (key) => saved.get(key), set: (key, value) => saved.set(key, value) },
      blocklist: () => blocklist,
      logger,
      debounceMs: 0,
      maxWaitMs: 0,
      pollMs: 60_000,
      catalog: {
        songsById: async (ids) => {
          asked.push(ids)
          // Apple knows every song but the fourth.
          return new Map(
            ids
              .filter((id) => id !== '4')
              .map((id) => [
                id,
                catalogSong(Number(id), { artUrl: `https://apple.example/${id}.jpg` }),
              ]),
          )
        },
      },
    })
    engine.start()
    await engine.refresh()
    await tick()

    const art = engine.view('guest-one', false).party!.upcoming.map((track) => track.artUrl)
    expect(art[0]).toBe('https://apple.example/2.jpg')
    // The fake speaker gives Song 4 no art of its own either.
    expect(art[2]).toBeNull()
    expect(asked).toEqual([['1', '2', '3', '4', '5']])

    // Looked up once: a later sync doesn't ask again.
    await engine.refresh()
    await tick()
    expect(asked).toHaveLength(1)
  })

  it('finds Apple’s artwork for library songs by name, the ones coming up first', async () => {
    engine.stop()
    // Songs from someone's own library: no catalogue id to look up.
    for (const item of await driver.getQueue(KITCHEN)) {
      const n = item.uri?.match(/song%3a(\d+)/)?.[1]
      item.uri = `x-sonos-http:librarytrack%3ai.lib${n}.mp4?sid=204&flags=8232&sn=2`
      item.artist = 'The Band'
    }
    saved.clear()
    const searched: string[] = []
    engine = new PartyEngine({
      driver,
      store,
      settings: { get: (key) => saved.get(key), set: (key, value) => saved.set(key, value) },
      blocklist: () => blocklist,
      logger,
      debounceMs: 0,
      maxWaitMs: 0,
      pollMs: 60_000,
      artSearchMs: 1,
      catalog: {
        songsById: async () => new Map(),
        search: async (term) => {
          searched.push(term)
          const n = term.match(/song (\d)/)?.[1]
          // Apple has every song but the third, under a slightly different name.
          if (n === '3') return [catalogSong(99, { title: 'Song 33', artist: 'The Band' })]
          return [
            catalogSong(98, { title: `Song ${n}`, artist: 'Someone Else' }),
            catalogSong(Number(n), {
              title: `Song ${n} (Remastered)`,
              artist: 'The Band & Friends',
              artUrl: `https://apple.example/${n}.jpg`,
            }),
          ]
        },
      },
    })
    engine.start()
    engine.begin(preset(), KITCHEN)
    engine.queueFilled('party-preset')
    await engine.idle()
    await new Promise((resolve) => setTimeout(resolve, 60))

    const view = engine.view('guest-one', false).party!
    expect(searched[0]).toBe(`song ${view.current!.title!.slice(5)} the band`)
    expect(searched).toHaveLength(5)
    const art = new Map([view.current!, ...view.upcoming].map((t) => [t.title, t.artUrl]))
    expect(art.get('Song 2')).toBe('https://apple.example/2.jpg')
    expect(art.get('Song 3') ?? '').not.toMatch(/apple/)
  })

  it('looks up the library songs someone is waiting on before the rest', async () => {
    engine.stop()
    for (const item of await driver.getQueue(KITCHEN)) {
      const n = item.uri?.match(/song%3a(\d+)/)?.[1]
      item.uri = `x-sonos-http:librarytrack%3ai.lib${n}.mp4?sid=204&flags=8232&sn=2`
      item.artist = 'The Band'
      item.artUrl = `http://10.0.0.5:1400/getaa?s=1&u=lib${n}`
    }
    saved.clear()
    const searched: string[] = []
    engine = new PartyEngine({
      driver,
      store,
      settings: { get: (key) => saved.get(key), set: (key, value) => saved.set(key, value) },
      blocklist: () => blocklist,
      logger,
      debounceMs: 0,
      maxWaitMs: 0,
      pollMs: 60_000,
      artSearchMs: 60_000,
      catalog: {
        songsById: async () => new Map(),
        search: async (term) => {
          searched.push(term)
          return []
        },
      },
    })
    engine.start()
    engine.begin(preset(), KITCHEN)
    engine.queueFilled('party-preset')
    await engine.idle()

    engine.artWanted('/getaa?s=1&u=lib5')
    await (engine as unknown as { searchArtwork(): Promise<void> }).searchArtwork()
    expect(searched).toEqual(['song 5 the band'])
  })

  it('tells a library song’s catalogue match by its title and artist', () => {
    const ours = { title: 'September', artist: 'Earth, Wind & Fire' }
    expect(sameSong(ours, { title: 'September', artist: 'Earth, Wind & Fire' })).toBe(true)
    expect(
      sameSong(ours, { title: 'September (2018 Remaster)', artist: 'Earth Wind and Fire' }),
    ).toBe(true)
    expect(sameSong(ours, { title: 'September - Live', artist: 'Earth, Wind & Fire' })).toBe(true)
    expect(sameSong(ours, { title: 'September', artist: 'Taylor Swift' })).toBe(false)
    expect(sameSong(ours, { title: 'Boogie Wonderland', artist: 'Earth, Wind & Fire' })).toBe(false)
    expect(
      sameSong({ title: 'Beyoncé', artist: 'Beyoncé' }, { title: 'Beyonce', artist: 'Beyonce' }),
    ).toBe(true)
  })

  it('finds the catalogue id behind song and library URIs', () => {
    expect(catalogueIdOf(song(7))).toBe('7')
    expect(catalogueIdOf('x-sonosapi-hls-static:song%3a8?sid=204&flags=8232&sn=2')).toBe('8')
    expect(catalogueIdOf('x-sonos-http:librarytrack%3aa.1643046866.mp4?sid=204')).toBe('1643046866')
    expect(catalogueIdOf('x-sonos-http:librarytrack%3ai.3VONltl1AGe.mp4?sid=204')).toBeNull()
  })

  it('survives a restart', async () => {
    engine.toggleVote('guest-one', idOf('Song 4'))
    engine.stop()
    engine = makeEngine()
    engine.start()
    await engine.idle()
    expect(upcoming()[0]).toBe('Song 4')
    expect(engine.view('guest-one', false).party?.upcoming[0]?.votedByMe).toBe(true)
  })

  it('shuffles the preset’s songs itself when the preset shuffles', async () => {
    engine.end('test')
    engine.begin(preset({ shuffle: true }), KITCHEN)
    engine.queueFilled('party-preset')
    await engine.idle()
    // Same songs, and the speaker plays them in the party's order.
    const order = upcoming()
    expect([...order].sort()).toEqual(['Song 2', 'Song 3', 'Song 4', 'Song 5'])
    expect((await speakerQueue()).slice(1)).toEqual(order.map((title) => title.split(' ')[1]))
  })
})
