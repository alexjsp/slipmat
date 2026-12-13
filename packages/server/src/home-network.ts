import { BlockList, isIPv4 } from 'node:net'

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
 * A private, loopback or link-local address. A VPN's addresses, such as Tailscale's 100.64.0.0/10,
 * aren't: anyone on the VPN can reach them, from anywhere.
 */
export function isHomeAddress(raw: string): boolean {
  const address = raw.startsWith('::ffff:') ? raw.slice('::ffff:'.length) : raw
  return homeNetwork.check(address, isIPv4(address) ? 'ipv4' : 'ipv6')
}
