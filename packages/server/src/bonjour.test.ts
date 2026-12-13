import type { NetworkInterfaceInfo } from 'node:os'
import { describe, expect, it } from 'vitest'
import { homeAddresses } from './bonjour.js'

const v4 = (address: string, internal = false) =>
  ({ address, family: 'IPv4', internal }) as NetworkInterfaceInfo

describe('homeAddresses', () => {
  it('advertises only the home network, not a VPN, loopback or link-local address', () => {
    expect(
      homeAddresses({
        lo: [v4('127.0.0.1', true)],
        br0: [
          v4('10.10.10.10'),
          { address: 'fe80::1', family: 'IPv6', internal: false } as NetworkInterfaceInfo,
        ],
        tailscale0: [v4('100.100.1.1')],
        eth1: [v4('169.254.3.4')],
      }),
    ).toEqual(['10.10.10.10'])
  })
})
