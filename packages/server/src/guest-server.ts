import { existsSync } from 'node:fs'
import { join } from 'node:path'
import fastifyStatic from '@fastify/static'
import fastifyWebsocket from '@fastify/websocket'
import Fastify, { type FastifyBaseLogger, type FastifyInstance } from 'fastify'
import type { Logger } from './logger.js'
import type { PartyEngine } from './party/engine.js'
import type { ITunesCatalog } from './party/itunes.js'
import { registerPartyRoutes } from './routes/party.js'
import type { SonosDriver } from './sonos/driver.js'

export type GuestServerDeps = {
  party: PartyEngine
  catalog: ITunesCatalog
  driver: Pick<SonosDriver, 'fetchArt'>
  logger: Logger
  publicUrl: () => string | null
  instance: string
  /** The built web app, when there is one. */
  webRoot: string
}

/**
 * The guest port: a server of its own holding the party and nothing else, so
 * that putting it on the internet can't expose anything more by mistake.
 * There's no sign-in here and no Host check: nobody is the host, every party
 * request needs the invite token, and the speakers are out of reach.
 */
export async function buildGuestServer(deps: GuestServerDeps): Promise<FastifyInstance> {
  const app = Fastify({
    loggerInstance: deps.logger as FastifyBaseLogger,
    // A tunnel or proxy on this machine or the LAN says who the guest really
    // is, which the per-address rate limits need.
    trustProxy: 'loopback, linklocal, uniquelocal',
  })
  await app.register(fastifyWebsocket)

  // The invite token is in the page's address; keep it out of the Referer
  // sent with artwork from Apple's servers.
  app.addHook('onSend', async (_request, reply) => {
    reply.header('referrer-policy', 'no-referrer')
  })

  await registerPartyRoutes(app, {
    mode: 'guest',
    party: deps.party,
    catalog: deps.catalog,
    logger: deps.logger,
    publicUrl: deps.publicUrl,
    driver: deps.driver,
    instance: deps.instance,
  })

  const hasWeb = existsSync(join(deps.webRoot, 'index.html'))
  if (hasWeb) {
    // The app's scripts, styles and icons, but no page but the party's.
    await app.register(fastifyStatic, { root: deps.webRoot, index: false, wildcard: false })
  }
  app.setNotFoundHandler((request, reply) => {
    const path = request.url.split('?')[0] ?? ''
    if (hasWeb && (path === '/party' || path.startsWith('/party/'))) {
      return reply.sendFile('index.html')
    }
    return reply.status(404).send({ error: 'not_found', message: 'Nothing here' })
  })

  return app
}
