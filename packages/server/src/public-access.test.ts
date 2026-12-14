import { describe, expect, it } from 'vitest'
import { createLogger } from './logger.js'
import { funnelFor, PublicAccessMonitor, type TailscaleStatus } from './public-access.js'

const HOST = 'slipmat.tail1234.ts.net'

function funnel(port: string, proxy: string): TailscaleStatus {
  return {
    dnsName: HOST,
    serveConfig: {
      Web: { [`${HOST}:${port}`]: { Handlers: { '/': { Proxy: proxy } } } },
      AllowFunnel: { [`${HOST}:${port}`]: true },
    },
  }
}

describe('funnelFor', () => {
  it('uses Funnel’s address when it points at the guest port', () => {
    expect(funnelFor(funnel('443', 'http://127.0.0.1:5545'), 5545)).toEqual({
      url: `https://${HOST}`,
      funnel: true,
      problem: null,
    })
    expect(funnelFor(funnel('8443', 'http://host.docker.internal:5545'), 5545).url).toBe(
      `https://${HOST}:8443`,
    )
  })

  it('finds a Funnel left running in a terminal', () => {
    const inTerminal: TailscaleStatus = {
      dnsName: HOST,
      serveConfig: { Foreground: { session: funnel('443', '127.0.0.1:5545').serveConfig! } },
    }
    expect(funnelFor(inTerminal, 5545)).toMatchObject({ url: `https://${HOST}`, funnel: true })
  })

  it('won’t use a Funnel that puts the rest of Slipmat on the internet', () => {
    const detected = funnelFor(funnel('443', 'http://127.0.0.1:5544'), 5545)
    expect(detected.funnel).toBe(false)
    expect(detected.problem).toMatch(/isn’t the guest port/)
  })

  it('says when Funnel is off, or Tailscale isn’t signed in', () => {
    expect(funnelFor({ dnsName: HOST, serveConfig: null }, 5545)).toMatchObject({
      url: `https://${HOST}`,
      funnel: false,
      problem: expect.stringMatching(/Funnel is off/),
    })
    expect(funnelFor({ dnsName: null, serveConfig: null }, 5545).problem).toMatch(/signed in/)
  })
})

describe('PublicAccessMonitor', () => {
  function monitor(
    options: {
      configuredUrl?: string
      tailscale?: TailscaleStatus | null
      answer?: (url: string, instance: string) => Response | Promise<Response>
    } = {},
  ) {
    const saved = new Map<string, string>()
    const fetched: string[] = []
    const access: PublicAccessMonitor = new PublicAccessMonitor({
      settings: { get: (key) => saved.get(key), set: (key, value) => saved.set(key, value) },
      configuredUrl: options.configuredUrl,
      guestPort: 5545,
      logger: createLogger({ logLevel: 'error' }),
      tailscale: async () => options.tailscale ?? null,
      fetch: async (input) => {
        const url = String(input)
        fetched.push(url)
        return options.answer
          ? options.answer(url, access.instance)
          : Response.json({ slipmat: 'guest', instance: access.instance })
      },
    })
    return { access, fetched }
  }

  it('prefers Settings, then SLIPMAT_PUBLIC_URL, then Tailscale Funnel', async () => {
    const { access } = monitor({
      configuredUrl: 'https://party.example.com',
      tailscale: funnel('443', 'http://127.0.0.1:5545'),
    })
    await access.recheck()
    expect(access.state()).toMatchObject({ url: 'https://party.example.com', source: 'env' })

    access.setSettingsUrl('https://typed.example.com/')
    expect(access.state()).toMatchObject({ url: 'https://typed.example.com', source: 'settings' })

    access.setSettingsUrl(null)
    const { access: detectedOnly } = monitor({ tailscale: funnel('443', 'http://127.0.0.1:5545') })
    await detectedOnly.recheck()
    expect(detectedOnly.state()).toMatchObject({ url: `https://${HOST}`, source: 'tailscale' })
  })

  it('says when the address changes, and only then', async () => {
    let changes = 0
    const saved = new Map<string, string>()
    const access = new PublicAccessMonitor({
      settings: { get: (key) => saved.get(key), set: (key, value) => saved.set(key, value) },
      configuredUrl: undefined,
      guestPort: 5545,
      logger: createLogger({ logLevel: 'error' }),
      tailscale: async () => null,
      fetch: async () => Response.json({}),
      onUrlChange: () => changes++,
    })
    access.setSettingsUrl('https://party.example.com')
    access.setSettingsUrl('https://party.example.com/')
    expect(changes).toBe(1)
    access.setSettingsUrl(null)
    expect(changes).toBe(2)
  })

  it('has no public address without one of them', async () => {
    const { access, fetched } = monitor({ tailscale: null })
    expect(await access.recheck()).toMatchObject({
      url: null,
      source: null,
      tailscale: null,
      check: { status: 'unchecked' },
    })
    expect(fetched).toEqual([])
  })

  it('checks the address reaches this Slipmat’s guest port', async () => {
    const { access, fetched } = monitor({ configuredUrl: 'https://party.example.com' })
    expect((await access.recheck()).check).toMatchObject({ status: 'ok', message: null })
    expect(fetched).toEqual(['https://party.example.com/api/party/reachable'])
  })

  it('explains what’s wrong when it doesn’t', async () => {
    const failing = async (answer: Parameters<typeof monitor>[0]['answer']) => {
      const { access } = monitor({ configuredUrl: 'https://party.example.com', answer })
      return (await access.recheck()).check
    }

    expect(
      await failing(() => {
        throw new TypeError('fetch failed')
      }),
    ).toMatchObject({ status: 'failed', message: expect.stringMatching(/Couldn’t reach/) })
    expect(
      await failing(() => Response.json({ error: 'not_found' }, { status: 404 })),
    ).toMatchObject({ message: expect.stringMatching(/isn’t Slipmat’s guest port.*5545/) })
    expect(
      await failing(() => Response.json({ slipmat: 'guest', instance: 'someone-else' })),
    ).toMatchObject({ message: expect.stringMatching(/different Slipmat/) })
  })
})
