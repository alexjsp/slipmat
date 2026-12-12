import type { Logger } from './logger.js'

export type BonjourAdvertiser = { stop(): Promise<void> }

export type BonjourOptions = {
  port: number
  version: string
  /** Whether a device needs the password to pair. */
  authRequired: boolean
  logger: Logger
}

/**
 * Advertises `_slipmat._tcp` so the iOS app can find the server without being
 * told its address.
 *
 * Uses ciao, the mDNS responder the HomeKit bridge already depends on, and
 * imports it only when called — which `index.ts` does after listening, so
 * `buildServer` (and every test) never touches the network this way.
 */
export async function startBonjour({
  port,
  version,
  authRequired,
  logger,
}: BonjourOptions): Promise<BonjourAdvertiser> {
  const log = logger.child({ component: 'bonjour' })
  const ciao = (await import('@homebridge/ciao')).default
  const responder = ciao.getResponder()
  const service = responder.createService({
    name: 'Slipmat',
    type: 'slipmat',
    port,
    txt: { version, auth: authRequired ? 'required' : 'none' },
  })
  await service.advertise()
  log.info({ port }, 'advertising _slipmat._tcp')

  return {
    async stop() {
      await service.end()
      await responder.shutdown()
    },
  }
}
