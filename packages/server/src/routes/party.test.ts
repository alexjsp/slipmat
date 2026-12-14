import { partySearchResponseSchema, partyStateSchema } from '@slipmat/shared'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { loadConfig } from '../config.js'
import { createLogger } from '../logger.js'
import { ITunesCatalog } from '../party/itunes.js'
import { buildServer, companionsOf } from '../server.js'
import { FakeSonosDriver } from '../sonos/fake-driver.js'

// The driver is the fake household, the database is in memory and Apple is a
// canned answer, so nothing here reaches a speaker or the internet.
const KITCHEN = 'RINCON_KITCHEN01400'
const song = (n: number) => `x-sonos-http:song%3a${n}.mp4?sid=204&flags=8232&sn=2`
const DEVICE = { 'x-slipmat-device': 'guest-device-1' }
/** A guest on the home port: their device, and the invite once a party starts. */
const GUEST: Record<string, string> = { ...DEVICE }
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
    GUEST['x-slipmat-invite'] = (await state({}, session)).party!.inviteToken
    return id
  }

  beforeEach(async () => {
    delete GUEST['x-slipmat-invite']
    appleCalls = []
    driver = new FakeSonosDriver()
    driver.setContainerContents(
      PLAYLIST,
      [1, 2, 3, 4, 5].map((n) => ({
        id: `Q:0/${n}`,
        title: `Song ${n}`,
        subtitle: null,
        album: null,
        artUrl: `http://10.0.0.5:1400/getaa?s=1&u=song${n}`,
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
    expect(await state({}, session)).toEqual({ party: null, isHost: true, publicUrl: null })
  })

  it('keeps the party to the signed in, the home network, and those with its invite', async () => {
    // Through the reverse proxy, from somewhere on the internet.
    const outside = { remoteAddress: '10.10.10.1' }
    const proxied = { 'x-forwarded-for': '203.0.113.9' }
    const asked = (headers: Record<string, string>) =>
      app.inject({
        method: 'GET',
        url: '/api/party',
        headers: { ...proxied, ...headers },
        ...outside,
      })
    expect((await asked(DEVICE)).statusCode).toBe(401)
    await startParty()

    expect((await asked(DEVICE)).statusCode).toBe(401)
    expect((await asked({ ...DEVICE, 'x-slipmat-invite': 'not-the-token' })).statusCode).toBe(404)
    expect((await asked(GUEST)).statusCode).toBe(200)
    const voted = await app.inject({
      method: 'POST',
      url: '/api/party/votes',
      headers: { ...proxied, ...DEVICE },
      payload: { trackId: (await state()).party!.upcoming[0]!.id },
      ...outside,
    })
    expect(voted.statusCode).toBe(401)

    // Straight from a phone on the Wi-Fi, as an app that found Slipmat with Bonjour.
    const atHome = await app.inject({
      method: 'GET',
      url: '/api/party',
      headers: DEVICE,
      remoteAddress: '192.168.1.40',
    })
    expect(atHome.statusCode).toBe(200)
    expect(atHome.json().isHost).toBe(false)
    const fromAfar = await app.inject({
      method: 'GET',
      url: '/api/party',
      headers: DEVICE,
      remoteAddress: '203.0.113.9',
    })
    expect(fromAfar.statusCode).toBe(401)
  })

  it('shows those not signed in only the party’s own artwork', async () => {
    await startParty()
    const art = (await state()).party!.current!.artUrl!
    const shown = await app.inject({ method: 'GET', url: art })
    expect(shown.statusCode).not.toBe(404)
    const other = `/api/art?zone=${KITCHEN}&path=${encodeURIComponent('/getaa?s=1&u=secret')}`
    expect((await app.inject({ method: 'GET', url: other })).statusCode).toBe(404)
    expect((await app.inject({ method: 'GET', url: other, cookies: session })).statusCode).not.toBe(
      404,
    )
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
      headers: { 'x-slipmat-invite': GUEST['x-slipmat-invite']! },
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
      headers: DEVICE,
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
    expect((await state({}, session)).party).toBeNull()
  })

  describe('through the guest port', () => {
    const guestPort = () => companionsOf(app).guest

    const inviteToken = async () => (await state()).party!.inviteToken

    it('needs the party’s invite token', async () => {
      await startParty()
      const token = await inviteToken()

      const without = await guestPort().inject({
        method: 'GET',
        url: '/api/party',
        headers: DEVICE,
      })
      expect(without.statusCode).toBe(404)
      const wrong = await guestPort().inject({
        method: 'GET',
        url: '/api/party',
        headers: { ...GUEST, 'x-slipmat-invite': 'not-the-token' },
      })
      expect(wrong.statusCode).toBe(404)

      const right = await guestPort().inject({
        method: 'GET',
        url: '/api/party',
        headers: { ...GUEST, 'x-slipmat-invite': token },
      })
      expect(right.statusCode).toBe(200)
      expect(partyStateSchema.parse(right.json()).party?.current).not.toBeNull()

      const inQuery = await guestPort().inject({
        method: 'GET',
        url: `/api/party?invite=${token}`,
        headers: GUEST,
      })
      expect(inQuery.statusCode).toBe(200)
    })

    it('lets guests vote, and never makes anyone the host', async () => {
      await startParty()
      const headers = { ...GUEST, 'x-slipmat-invite': await inviteToken() }
      const { party } = partyStateSchema.parse(
        (
          await guestPort().inject({ method: 'GET', url: '/api/party', headers, cookies: session })
        ).json(),
      )
      const voted = await guestPort().inject({
        method: 'POST',
        url: '/api/party/votes',
        headers,
        payload: { trackId: party!.upcoming.at(-1)!.id },
      })
      expect(voted.statusCode).toBe(200)
      expect(partyStateSchema.parse(voted.json()).isHost).toBe(false)

      for (const [method, url] of [
        ['POST', '/api/party/end'],
        ['POST', '/api/party/start'],
        ['POST', '/api/party/invite'],
        ['DELETE', `/api/party/tracks/${party!.upcoming[0]!.id}`],
      ] as const) {
        const res = await guestPort().inject({
          method,
          url,
          headers,
          cookies: session,
          payload: {},
        })
        expect(res.statusCode, `${method} ${url}`).toBe(404)
      }
      expect((await state()).party).not.toBeNull()
    })

    it('has nothing but the party', async () => {
      await startParty()
      const headers = { 'x-slipmat-invite': await inviteToken() }
      for (const url of ['/api/system', '/api/presets', '/api/health', '/api/devices', '/']) {
        const res = await guestPort().inject({ method: 'GET', url, headers, cookies: session })
        expect(res.statusCode, url).toBe(404)
      }
    })

    it('shows the party’s own artwork, and nothing else from the speakers', async () => {
      await startParty()
      const { party } = await state()
      const art = party!.current!.artUrl!
      expect(art).toMatch(/^\/api\/art\?/)
      expect((await guestPort().inject({ method: 'GET', url: art })).statusCode).toBe(200)

      const elsewhere = `/api/art?zone=${KITCHEN}&path=${encodeURIComponent('/status/accounts')}`
      expect(
        (await app.inject({ method: 'GET', url: elsewhere, cookies: session })).statusCode,
      ).toBe(200)
      expect((await guestPort().inject({ method: 'GET', url: elsewhere })).statusCode).toBe(404)
    })

    it('stops taking the old link once the host makes a new one', async () => {
      await startParty()
      const old = await inviteToken()
      expect(
        (await app.inject({ method: 'POST', url: '/api/party/invite', headers: GUEST })).statusCode,
      ).toBe(403)
      const reset = await app.inject({ method: 'POST', url: '/api/party/invite', cookies: session })
      const fresh = partyStateSchema.parse(reset.json()).party!.inviteToken
      expect(fresh).not.toBe(old)

      const withOld = await guestPort().inject({
        method: 'GET',
        url: '/api/party',
        headers: { ...GUEST, 'x-slipmat-invite': old },
      })
      expect(withOld.statusCode).toBe(404)
      const withNew = await guestPort().inject({
        method: 'GET',
        url: '/api/party',
        headers: { ...GUEST, 'x-slipmat-invite': fresh },
      })
      expect(withNew.statusCode).toBe(200)
    })

    it('tells guests watching when the party ends, and lets them go', async () => {
      await startParty()
      await guestPort().ready()
      const socket = await guestPort().injectWS(
        `/api/party/events?device=guest-device-1&invite=${await inviteToken()}`,
      )
      const states: unknown[] = []
      const closed = new Promise<void>((resolve) => socket.on('close', () => resolve()))
      socket.on('message', (raw: Buffer) => states.push(JSON.parse(raw.toString()).state.party))
      await app.inject({ method: 'POST', url: '/api/party/end', cookies: session })
      await closed
      expect(states.at(-1)).toBeNull()
    })

    it('answers the reachability check as this Slipmat', async () => {
      const res = await guestPort().inject({ method: 'GET', url: '/api/party/reachable' })
      expect(res.json()).toEqual({
        slipmat: 'guest',
        instance: companionsOf(app).publicAccess.instance,
      })
      expect((await app.inject({ method: 'GET', url: '/api/party/reachable' })).statusCode).toBe(
        404,
      )
    })
  })
})
