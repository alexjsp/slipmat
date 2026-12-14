import { type NetworkInterfaceInfo, networkInterfaces } from 'node:os'
import { isHomeAddress } from './home-network.js'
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
  const advertised = homeAddresses(networkInterfaces())
  const ciao = (await import('@homebridge/ciao')).default
  const responder = ciao.getResponder()
  const service = responder.createService({
    name: 'Slipmat',
    type: 'slipmat',
    port,
    txt: { version, auth: authRequired ? 'required' : 'none' },
    // Left to itself it advertises every address, VPN ones included, and a device can end up
    // with one it can't reach, or one the server doesn't count as home.
    ...(advertised.length > 0 ? { restrictedAddresses: advertised } : {}),
  })
  await service.advertise()
  log.info({ port, addresses: advertised }, 'advertising _slipmat._tcp')

  return {
    async stop() {
      await service.end()
      await responder.shutdown()
    },
  }
}

/** The server's own addresses on the home network, to advertise: IPv4, not loopback or link-local. */
export function homeAddresses(interfaces: NodeJS.Dict<NetworkInterfaceInfo[]>): string[] {
  return Object.values(interfaces)
    .flatMap((addresses) => addresses ?? [])
    .filter((info) => info.family === 'IPv4' && !info.internal)
    .map((info) => info.address)
    .filter((address) => isHomeAddress(address) && !address.startsWith('169.254.'))
}
