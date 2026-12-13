import { partySearchResponseSchema, partyStateSchema } from '@slipmat/shared'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { loadConfig } from '../config.js'
import { createLogger } from '../logger.js'
import { ITunesCatalog } from '../party/itunes.js'
import { buildServer } from '../server.js'
import { FakeSonosDriver } from '../sonos/fake-driver.js'

// The driver is the fake household, the database is in memory and Apple is a
// canned answer, so nothing here reaches a speaker or the internet.
const KITCHEN = 'RINCON_KITCHEN01400'
const song = (n: number) => `x-sonos-http:song%3a${n}.mp4?sid=204&flags=8232&sn=2`
const GUEST = { 'x-slipmat-device': 'guest-device-1' }
/** One source that expands into five songs, as a playlist does. */
const PLAYLIST = 'x-rincon-cpcontainer:1006206cplaylist%3apl.party?sid=204&flags=8300&sn=2'

function itunesResult(id: number, overrides: Record<string, unknown> = {}) {
  return {
    wrapperType: 'track',
    kind: 'song',
    trackId: id,
    trackName: `Found ${id}`,
    artistName: 'Band',
    collectionName: 'Album',
    artworkUrl100: `https://is1-ssl.mzstatic.com/image/${id}/100x100bb.jpg`,
    trackTimeMillis: 200_000,
    trackExplicitness: 'notExplicit',
    ...overrides,
  }
}

describe('party routes', () => {
  let app: Awaited<ReturnType<typeof buildServer>>
  let driver: FakeSonosDriver
  let appleCalls: string[]
  let session: Record<string, string>

  const fakeApple = async (url: string) => {
    appleCalls.push(url)
    const results = url.includes('lookup')
      ? new URL(url).searchParams
          .get('id')!
          .split(',')
          .map((id) => itunesResult(Number(id)))
      : [itunesResult(10), itunesResult(11, { trackExplicitness: 'explicit' }), itunesResult(2)]
    return new Response(JSON.stringify({ results }), { status: 200 })
  }

  const state = async (headers: Record<string, string> = GUEST, cookies = {}) => {
    const res = await app.inject({ method: 'GET', url: '/api/party', headers, cookies })
    expect(res.statusCode).toBe(200)
    return partyStateSchema.parse(res.json())
  }

  /** A party preset with five Apple Music songs, playing in the kitchen. */
  const startParty = async (overrides: Record<string, unknown> = {}) => {
    const created = await app.inject({
      method: 'POST',
      url: '/api/presets',
      cookies: session,
      payload: {
        name: 'Party',
        zones: [{ zoneId: KITCHEN, volume: 20, isCoordinator: true }],
        sources: [{ kind: 'raw_uri', ref: PLAYLIST, label: 'Party mix' }],
        shuffle: false,
        partyMode: true,
        ...overrides,
      },
    })
    expect(created.statusCode).toBe(201)
    const id = created.json().preset.id
    const activated = await app.inject({
      method: 'POST',
      url: `/api/presets/${id}/activate`,
      cookies: session,
    })
    expect(activated.statusCode).toBe(200)
    // Let the queue fill and the party read it.
    for (let i = 0; i < 40; i++) await new Promise((resolve) => setTimeout(resolve, 0))
    return id
  }

  beforeEach(async () => {
    appleCalls = []
    driver = new FakeSonosDriver()
    driver.setContainerContents(
      PLAYLIST,
      [1, 2, 3, 4, 5].map((n) => ({
        id: `Q:0/${n}`,
        title: `Song ${n}`,
        subtitle: null,
        album: null,
        artUrl: null,
        isContainer: false,
        uri: song(n),
        metadata: null,
      })),
    )
    app = await buildServer({
      config: loadConfig({
        SLIPMAT_LOG_LEVEL: 'error',
        SLIPMAT_FAKE_SONOS: '1',
        SLIPMAT_DATA_DIR: ':memory:',
        SLIPMAT_PASSWORD: 'hunter2',
        SLIPMAT_SESSION_SECRET: 'x'.repeat(32),
      }),
      logger: createLogger({ logLevel: 'error' }),
      driver,
      catalog: new ITunesCatalog({ country: 'gb', fetch: fakeApple }),
    })
    const login = await app.inject({
      method: 'POST',
      url: '/api/auth/login',
      payload: { password: 'hunter2' },
    })
    const cookie = login.cookies[0]!
    session = { [cookie.name]: cookie.value }
  })

  afterEach(async () => {
    await app.close()
  })

  it('shows no party until a party preset plays', async () => {
    expect(await state()).toEqual({ party: null, isHost: false })
  })

  it('lets guests see and vote without signing in', async () => {
    await startParty()
    const before = await state()
    expect(before.isHost).toBe(false)
    expect(before.party?.current).not.toBeNull()
    const last = before.party!.upcoming.at(-1)!

    const voted = await app.inject({
      method: 'POST',
      url: '/api/party/votes',
      headers: GUEST,
      payload: { trackId: last.id },
    })
    expect(voted.statusCode).toBe(200)
    expect(partyStateSchema.parse(voted.json()).party?.upcoming[0]).toMatchObject({
      id: last.id,
      votes: 1,
      votedByMe: true,
    })
  })

  it('needs a device id to vote', async () => {
    await startParty()
    const { party } = await state()
    const res = await app.inject({
      method: 'POST',
      url: '/api/party/votes',
      payload: { trackId: party!.upcoming[0]!.id },
    })
    expect(res.statusCode).toBe(400)
  })

  it('keeps the rest of the API behind the password', async () => {
    await startParty()
    expect((await app.inject({ method: 'GET', url: '/api/system' })).statusCode).toBe(401)
  })

  it('gives the host, and only the host, removal and End Party', async () => {
    await startParty()
    const { party } = await state()
    const target = party!.upcoming[1]!.id

    const asGuest = await app.inject({
      method: 'DELETE',
      url: `/api/party/tracks/${target}`,
      headers: GUEST,
    })
    expect(asGuest.statusCode).toBe(403)

    expect((await state(GUEST, session)).isHost).toBe(true)
    const asHost = await app.inject({
      method: 'DELETE',
      url: `/api/party/tracks/${target}`,
      cookies: session,
    })
    expect(asHost.statusCode).toBe(200)
    expect(partyStateSchema.parse(asHost.json()).party?.upcoming.map((t) => t.id)).not.toContain(
      target,
    )

    expect(
      (await app.inject({ method: 'POST', url: '/api/party/end', headers: GUEST })).statusCode,
    ).toBe(403)
    const ended = await app.inject({ method: 'POST', url: '/api/party/end', cookies: session })
    expect(partyStateSchema.parse(ended.json()).party).toBeNull()
  })

  it('searches Apple Music, marking what is queued and hiding explicit songs when asked', async () => {
    await startParty({ partyHideExplicit: true })
    const res = await app.inject({
      method: 'GET',
      url: '/api/party/search?q=found',
      headers: GUEST,
    })
    expect(res.statusCode).toBe(200)
    const { results } = partySearchResponseSchema.parse(res.json())
    expect(results.map((r) => r.appleMusicId)).toEqual(['10', '2'])
    expect(results[0]).toMatchObject({ queuedTrackId: null, blocked: false })
    expect(results[1]?.queuedTrackId).not.toBeNull()
    expect(appleCalls[0]).toContain('country=gb')
  })

  it('adds a song from search with the guest’s vote', async () => {
    await startParty()
    const res = await app.inject({
      method: 'POST',
      url: '/api/party/tracks',
      headers: GUEST,
      payload: { appleMusicId: '42' },
    })
    expect(res.statusCode).toBe(200)
    expect(partyStateSchema.parse(res.json()).party?.upcoming[0]).toMatchObject({
      title: 'Found 42',
      votes: 1,
      votedByMe: true,
      addedByGuest: true,
    })
    expect(driver.queueOf(KITCHEN)).toContain(song(42))
  })

  it('slows down a guest who searches too often', async () => {
    await startParty()
    const statuses: number[] = []
    for (let i = 0; i < 12; i++) {
      const res = await app.inject({
        method: 'GET',
        url: `/api/party/search?q=s${i}`,
        headers: GUEST,
      })
      statuses.push(res.statusCode)
    }
    expect(statuses.slice(0, 10).every((status) => status === 200)).toBe(true)
    expect(statuses.at(-1)).toBe(429)
  })

  it('lets only the host start a party on what’s already playing', async () => {
    await startParty()
    await app.inject({ method: 'POST', url: '/api/party/end', cookies: session })

    const payload = { groupId: KITCHEN, hideExplicit: true }
    const asGuest = await app.inject({
      method: 'POST',
      url: '/api/party/start',
      headers: GUEST,
      payload,
    })
    expect(asGuest.statusCode).toBe(403)

    const asHost = await app.inject({
      method: 'POST',
      url: '/api/party/start',
      cookies: session,
      payload,
    })
    expect(asHost.statusCode).toBe(200)
    expect(partyStateSchema.parse(asHost.json()).party).toMatchObject({
      presetId: null,
      hideExplicit: true,
    })
  })

  it('ends when another preset takes over the party’s speakers', async () => {
    await startParty()
    const other = await app.inject({
      method: 'POST',
      url: '/api/presets',
      cookies: session,
      payload: {
        name: 'Quiet',
        zones: [{ zoneId: KITCHEN, volume: 10, isCoordinator: true }],
        sources: [{ kind: 'raw_uri', ref: song(9), label: 'Song 9' }],
      },
    })
    await app.inject({
      method: 'POST',
      url: `/api/presets/${other.json().preset.id}/activate`,
      cookies: session,
    })
    expect((await state()).party).toBeNull()
  })
})
