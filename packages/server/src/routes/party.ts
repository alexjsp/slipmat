import { BlockList, isIPv4 } from 'node:net'
import {
  PARTY_DEVICE_HEADER,
  PARTY_INVITE_HEADER,
  type PartyEvent,
  type PartySearchResponse,
  partyAddInputSchema,
  partyDeviceIdSchema,
  partyStartInputSchema,
  partyVoteInputSchema,
} from '@slipmat/shared'
import type { FastifyInstance, FastifyReply, FastifyRequest } from 'fastify'
import { z } from 'zod'
import type { Logger } from '../logger.js'
import { type PartyEngine, PartyError } from '../party/engine.js'
import { type ITunesCatalog, RateLimiter } from '../party/itunes.js'
import { REACHABLE_PATH } from '../public-access.js'
import { type ArtCache, serveArt } from '../sonos/art-cache.js'

export type PartyRoutesDeps = {
  party: PartyEngine
  catalog: ITunesCatalog
  logger: Logger
  /** Where guests outside the house reach the party, if anywhere. */
  publicUrl: () => string | null
} & (
  | {
      /** The main port: on the home network, alongside everything else. */
      mode: 'home'
      /** Signed in, a paired device, or no password set: the host. */
      isHost: (request: FastifyRequest) => boolean
    }
  | {
      /**
       * The guest port, which a tunnel may put on the internet. Everyone is a
       * guest, every request needs the party's invite token, and the host's
       * routes aren't here at all.
       */
      mode: 'guest'
      art: Pick<ArtCache, 'get'>
      /** Answers the reachability check, so it knows it found this Slipmat. */
      instance: string
    }
)

// IPv4 private, loopback and link-local ranges, and their IPv6 counterparts.
const homeNetwork = new BlockList()
for (const [address, prefix] of [
  ['10.0.0.0', 8],
  ['172.16.0.0', 12],
  ['192.168.0.0', 16],
  ['127.0.0.0', 8],
  ['169.254.0.0', 16],
] as const) {
  homeNetwork.addSubnet(address, prefix, 'ipv4')
}
homeNetwork.addSubnet('fc00::', 7, 'ipv6')
homeNetwork.addSubnet('fe80::', 10, 'ipv6')
homeNetwork.addAddress('::1', 'ipv6')

/**
 * Straight from a device on the home network: a private address, and no sign
 * of a proxy in between. A reverse proxy is on the home network too, but says
 * who it's passing on, and that's someone out on the internet.
 */
export function fromHomeNetwork(request: FastifyRequest): boolean {
  const { headers } = request
  if (headers['x-forwarded-for'] || headers.forwarded || headers['x-real-ip']) return false
  const raw = request.socket.remoteAddress
  if (!raw) return false
  const address = raw.startsWith('::ffff:') ? raw.slice('::ffff:'.length) : raw
  return homeNetwork.check(address, isIPv4(address) ? 'ipv4' : 'ipv6')
}

const PARTY_OVER = 'This party is over, or the host has changed the invite link'

/** The invite token a request carries: a header, or `?invite=` where it can't send one. */
function inviteFrom(request: FastifyRequest): string | null {
  const query = request.query as { invite?: unknown } | undefined
  const raw = request.headers[PARTY_INVITE_HEADER] ?? query?.invite
  const token = Array.isArray(raw) ? raw[0] : raw
  return typeof token === 'string' && token ? token : null
}

const artQuerySchema = z.object({ zone: z.string().min(1), path: z.string().min(1) })

/**
 * The party, as guests see it. Every route here is public; the ones only the
 * host may use check for themselves.
 */
export async function registerPartyRoutes(app: FastifyInstance, deps: PartyRoutesDeps) {
  const { party, catalog, logger, publicUrl } = deps
  const isHost = deps.mode === 'home' ? deps.isHost : () => false
  // Per guest, and per address so a guest can't dodge it by making up new ids.
  const votes = new RateLimiter(30, 60_000)
  const searches = new RateLimiter(10, 60_000)
  const adds = new RateLimiter(10, 60_000)

  const deviceFrom = (request: FastifyRequest): string | null => {
    const query = request.query as { device?: unknown } | undefined
    const raw = request.headers[PARTY_DEVICE_HEADER] ?? query?.device
    const parsed = partyDeviceIdSchema.safeParse(Array.isArray(raw) ? raw[0] : raw)
    return parsed.success ? parsed.data : null
  }

  const requireDevice = (request: FastifyRequest): string => {
    const device = deviceFrom(request)
    if (!device) throw new PartyError(`Send a ${PARTY_DEVICE_HEADER} header`, 400)
    return device
  }

  const limit = (limiter: RateLimiter, request: FastifyRequest, device: string | null) => {
    const ok = limiter.take(`device:${device ?? '-'}`) && limiter.take(`ip:${request.ip}`)
    if (!ok) throw new PartyError('Slow down a little and try again in a moment', 429)
  }

  const requireHost = (request: FastifyRequest) => {
    if (!isHost(request)) throw new PartyError('Only the host can do that', 403)
  }

  const view = (request: FastifyRequest) => ({
    ...party.view(deviceFrom(request), isHost(request)),
    publicUrl: publicUrl(),
  })

  const fail = (reply: FastifyReply, err: unknown) => {
    if (err instanceof PartyError) {
      return reply.status(err.status).send({ error: 'party', message: err.message })
    }
    if (err instanceof z.ZodError) {
      return reply.status(400).send({ error: 'invalid', message: 'That request didn’t make sense' })
    }
    throw err
  }

  if (deps.mode === 'guest') {
    const { art, instance } = deps
    app.get(REACHABLE_PATH, async () => ({ slipmat: 'guest', instance }))

    // Needs the invite token, which the link carries. The artwork doesn't (an
    // image can't send a header), but is only ever the party's own.
    app.addHook('onRequest', async (request, reply) => {
      const route = request.routeOptions.url
      if (!route?.startsWith('/api/party') || route === REACHABLE_PATH) return
      if (!party.acceptsInvite(inviteFrom(request))) {
        return reply.status(404).send({ error: 'party', message: PARTY_OVER })
      }
    })

    app.get('/api/art', async (request, reply) => {
      const query = artQuerySchema.safeParse(request.query)
      if (!query.success || !party.showsArt(query.data.zone, query.data.path)) {
        return reply.status(404).send({ error: 'not_found', message: 'Artwork unavailable' })
      }
      return serveArt(art, query.data.zone, query.data.path, reply)
    })
  }

  if (deps.mode === 'home') {
    // Someone who isn't signed in is a guest here too, so needs the invite,
    // or a password would keep out everything but the party, unless they're
    // on the home network itself (an app that found Slipmat with Bonjour).
    // Without a password everyone counts as signed in, as on the rest of this
    // port.
    app.addHook('onRequest', async (request, reply) => {
      const route = request.routeOptions.url
      if (!route?.startsWith('/api/party') || isHost(request) || fromHomeNetwork(request)) return
      const token = inviteFrom(request)
      if (party.acceptsInvite(token)) return
      if (token === null) {
        return reply.status(401).send({ error: 'unauthorized', message: 'Sign in required' })
      }
      return reply.status(404).send({ error: 'party', message: PARTY_OVER })
    })
  }

  app.get('/api/party', async (request) => view(request))

  app.get('/api/party/events', { websocket: true }, (socket, request) => {
    const device = deviceFrom(request)
    const host = isHost(request)
    // Through the guest port, an invite lets someone into one party: when it
    // ends they're told, and not carried on into the next.
    const partyId = deps.mode === 'guest' ? party.view(null, false).party?.id : undefined
    const send = () => {
      if (socket.readyState !== socket.OPEN) return
      const state = { ...party.view(device, host), publicUrl: publicUrl() }
      if (partyId !== undefined && state.party?.id !== partyId) {
        const over: PartyEvent = { type: 'party', state: { ...state, party: null } }
        socket.send(JSON.stringify(over))
        socket.close()
        return
      }
      const event: PartyEvent = { type: 'party', state }
      socket.send(JSON.stringify(event))
    }
    send()
    party.on('change', send)
    const detach = () => party.off('change', send)
    socket.on('close', detach)
    socket.on('error', detach)
  })

  app.get('/api/party/search', async (request, reply) => {
    try {
      const { q } = z.object({ q: z.string().trim().min(1).max(100) }).parse(request.query)
      const device = deviceFrom(request)
      if (!party.active) throw new PartyError('There’s no party on', 404)
      limit(searches, request, device)
      let songs: Awaited<ReturnType<ITunesCatalog['search']>>
      try {
        songs = await catalog.search(q)
      } catch (err) {
        logger.warn({ err }, 'party search failed')
        throw new PartyError('Apple Music search isn’t answering right now', 502)
      }
      const response: PartySearchResponse = {
        results: songs
          .filter((song) => !(party.hideExplicit && song.explicit))
          .map((song) => ({
            ...song,
            blocked: party.blocked(song),
            queuedTrackId: party.queuedTrackId(song.appleMusicId),
          })),
      }
      return response
    } catch (err) {
      return fail(reply, err)
    }
  })

  app.post('/api/party/votes', async (request, reply) => {
    try {
      const device = requireDevice(request)
      const { trackId } = partyVoteInputSchema.parse(request.body)
      limit(votes, request, device)
      party.toggleVote(device, trackId)
      return view(request)
    } catch (err) {
      return fail(reply, err)
    }
  })

  app.post('/api/party/tracks', async (request, reply) => {
    try {
      const device = requireDevice(request)
      const { appleMusicId } = partyAddInputSchema.parse(request.body)
      if (!party.active) throw new PartyError('There’s no party on', 404)
      limit(adds, request, device)
      // Looked up rather than taken from the guest, so nobody can queue a song
      // under someone else's title.
      const song = await catalog.song(appleMusicId).catch(() => null)
      if (!song) throw new PartyError('Apple Music doesn’t know that song', 404)
      await party.add(device, song)
      return view(request)
    } catch (err) {
      return fail(reply, err)
    }
  })

  if (deps.mode === 'guest') return

  app.delete('/api/party/tracks/:id', async (request, reply) => {
    try {
      requireHost(request)
      const { id } = z.object({ id: z.string().min(1) }).parse(request.params)
      await party.remove(id)
      return view(request)
    } catch (err) {
      return fail(reply, err)
    }
  })

  app.post('/api/party/start', async (request, reply) => {
    try {
      requireHost(request)
      const { groupId, ...options } = partyStartInputSchema.parse(request.body)
      await party.adopt(groupId, options)
      return view(request)
    } catch (err) {
      return fail(reply, err)
    }
  })

  app.post('/api/party/end', async (request, reply) => {
    try {
      requireHost(request)
      party.end('the host ended it')
      return view(request)
    } catch (err) {
      return fail(reply, err)
    }
  })

  app.post('/api/party/invite', async (request, reply) => {
    try {
      requireHost(request)
      party.resetInvite()
      return view(request)
    } catch (err) {
      return fail(reply, err)
    }
  })
}
