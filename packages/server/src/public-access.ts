import { randomUUID } from 'node:crypto'
import { request as httpRequest } from 'node:http'
import type { PublicAccess, PublicUrlSource } from '@slipmat/shared'
import type { Logger } from './logger.js'

const SETTINGS_KEY = 'public_url'
/** The guest port answers this, and only the guest port. */
export const REACHABLE_PATH = '/api/party/reachable'
const REFRESH_MS = 60_000
const RECHECK_MS = 5 * 60_000
const CHECK_TIMEOUT_MS = 8000

export type TailscaleStatus = {
  /** The machine's MagicDNS name, without the trailing dot. */
  dnsName: string | null
  /** What `tailscale serve` / `funnel` is set to, as the LocalAPI returns it. */
  serveConfig: ServeConfig | null
}

type ServeConfig = {
  Web?: Record<string, { Handlers?: Record<string, { Proxy?: string }> }>
  AllowFunnel?: Record<string, boolean>
  /** Each `tailscale funnel` left running in a terminal (no `--bg`) keeps its own here. */
  Foreground?: Record<string, ServeConfig>
}

export type PublicAccessDeps = {
  settings: { get(key: string): string | undefined; set(key: string, value: string): void }
  /** SLIPMAT_PUBLIC_URL. */
  configuredUrl: string | undefined
  guestPort: number
  logger: Logger
  /** Null when there's no tailscaled to ask. */
  tailscale: () => Promise<TailscaleStatus | null>
  fetch?: typeof fetch
  now?: () => number
  /** The public address changed, so invites showing the old one are out of date. */
  onUrlChange?: () => void
}

type Detected = NonNullable<PublicAccess['tailscale']>

/**
 * Where guests outside the house reach the party, and whether they can.
 *
 * The address is the one typed into Settings, else SLIPMAT_PUBLIC_URL, else
 * Tailscale Funnel's when it points at the guest port. Whichever it is gets
 * checked by fetching it from here: tunnels fail quietly, and the host would
 * otherwise find out from a guest whose link doesn't load.
 */
export class PublicAccessMonitor {
  /** Lets the check tell this Slipmat's guest port from anything else answering. */
  readonly instance = randomUUID()
  private detected: Detected | null = null
  private check: PublicAccess['check'] = { status: 'unchecked', message: null, checkedAt: null }
  private checkedUrl: string | null = null
  private checking: Promise<void> | null = null
  private refreshTimer: NodeJS.Timeout | undefined
  private recheckTimer: NodeJS.Timeout | undefined
  private readonly fetch: typeof fetch

  constructor(private readonly deps: PublicAccessDeps) {
    this.fetch = deps.fetch ?? fetch
  }

  async start() {
    await this.detect()
    void this.runCheck()
    this.refreshTimer = setInterval(() => void this.detect(), REFRESH_MS)
    this.refreshTimer.unref()
    this.recheckTimer = setInterval(() => void this.runCheck(), RECHECK_MS)
    this.recheckTimer.unref()
  }

  stop() {
    clearInterval(this.refreshTimer)
    clearInterval(this.recheckTimer)
  }

  /** The public address, without a trailing slash, or null when there isn't one. */
  url(): string | null {
    return this.resolve().url
  }

  state(): PublicAccess {
    const { url, source } = this.resolve()
    return {
      url,
      source,
      guestPort: this.deps.guestPort,
      settingsUrl: this.settingsUrl(),
      tailscale: this.detected,
      check:
        url === this.checkedUrl
          ? this.check
          : { status: 'unchecked', message: null, checkedAt: null },
    }
  }

  setSettingsUrl(url: string | null) {
    const before = this.resolve().url
    this.deps.settings.set(SETTINGS_KEY, url ? url.replace(/\/+$/, '') : '')
    this.urlMayHaveChanged(before)
  }

  /** Check now, and wait for the answer. */
  async recheck(): Promise<PublicAccess> {
    await this.detect()
    await this.runCheck()
    return this.state()
  }

  private settingsUrl(): string | null {
    return this.deps.settings.get(SETTINGS_KEY) || null
  }

  private resolve(): { url: string | null; source: PublicUrlSource | null } {
    const typed = this.settingsUrl()
    if (typed) return { url: typed, source: 'settings' }
    if (this.deps.configuredUrl) return { url: this.deps.configuredUrl, source: 'env' }
    if (this.detected?.funnel && this.detected.url) {
      return { url: this.detected.url, source: 'tailscale' }
    }
    return { url: null, source: null }
  }

  private async detect() {
    let status: TailscaleStatus | null = null
    try {
      status = await this.deps.tailscale()
    } catch (err) {
      this.deps.logger.debug({ err }, 'could not read Tailscale’s status')
    }
    const before = this.resolve().url
    this.detected = status ? funnelFor(status, this.deps.guestPort) : null
    this.urlMayHaveChanged(before)
  }

  private urlMayHaveChanged(before: string | null) {
    if (this.resolve().url === before) return
    this.deps.onUrlChange?.()
    void this.runCheck()
  }

  private runCheck(): Promise<void> {
    // One at a time; a second caller waits for the one in flight.
    this.checking ??= this.checkOnce().finally(() => {
      this.checking = null
    })
    return this.checking
  }

  private async checkOnce() {
    const url = this.resolve().url
    if (!url) {
      this.checkedUrl = null
      return
    }
    const message = await this.problemReaching(url)
    this.checkedUrl = url
    this.check = {
      status: message ? 'failed' : 'ok',
      message,
      checkedAt: new Date(this.deps.now?.() ?? Date.now()).toISOString(),
    }
    if (message) this.deps.logger.warn({ url, message }, 'guests outside can’t reach the party')
  }

  /** Null when the address reaches this Slipmat's guest port. */
  private async problemReaching(url: string): Promise<string | null> {
    const signal = AbortSignal.timeout(CHECK_TIMEOUT_MS)
    let res: Response
    try {
      res = await this.fetch(`${url}${REACHABLE_PATH}`, { signal, redirect: 'follow' })
    } catch (err) {
      const reason =
        err instanceof Error && err.name === 'TimeoutError' ? 'it timed out' : 'no answer'
      return `Couldn’t reach ${url} from here (${reason}). Check the tunnel is running.`
    }
    const body = (await res.json().catch(() => null)) as { instance?: unknown } | null
    if (!res.ok || typeof body?.instance !== 'string') {
      return `Something answers at ${url}, but it isn’t Slipmat’s guest port. Point the tunnel at port ${this.deps.guestPort}.`
    }
    if (body.instance !== this.instance) {
      return `${url} reaches a different Slipmat.`
    }
    return null
  }
}

/** What Tailscale's serve config means for guests. Exported for tests. */
export function funnelFor(status: TailscaleStatus, guestPort: number): Detected {
  const host = status.dnsName
  if (!host) return { url: null, funnel: false, problem: 'Tailscale isn’t signed in yet.' }
  const configs = status.serveConfig
    ? [status.serveConfig, ...Object.values(status.serveConfig.Foreground ?? {})]
    : []
  const web = Object.assign({}, ...configs.map((config) => config.Web ?? {})) as NonNullable<
    ServeConfig['Web']
  >
  const funnels = configs
    .flatMap((config) => Object.entries(config.AllowFunnel ?? {}))
    .filter(([, on]) => on)
    .map(([hostPort]) => hostPort)
  const targetsOf = (hostPort: string) =>
    Object.values(web[hostPort]?.Handlers ?? {})
      .map((handler) => handler.Proxy)
      .filter((proxy): proxy is string => !!proxy)
  const toGuest = (proxy: string) => portOf(proxy) === guestPort
  const guestFunnel = funnels.find((hostPort) => targetsOf(hostPort).some(toGuest))
  if (guestFunnel) {
    const port = guestFunnel.slice(guestFunnel.lastIndexOf(':') + 1)
    return {
      url: port === '443' ? `https://${host}` : `https://${host}:${port}`,
      funnel: true,
      problem: null,
    }
  }
  const tailnetUrl = `https://${host}`
  const elsewhere = funnels.flatMap(targetsOf).find((proxy) => !toGuest(proxy))
  if (elsewhere) {
    return {
      url: tailnetUrl,
      funnel: false,
      problem: `Funnel points at ${elsewhere}, which isn’t the guest port. Point it at port ${guestPort}, so the internet only sees the party.`,
    }
  }
  return {
    url: tailnetUrl,
    funnel: false,
    problem: `Funnel is off, so only devices on your tailnet can reach Slipmat. Turn it on for port ${guestPort} to let guests in from anywhere.`,
  }
}

function portOf(proxy: string): number | null {
  try {
    const parsed = new URL(proxy.includes('://') ? proxy : `http://${proxy}`)
    if (parsed.port) return Number(parsed.port)
    return parsed.protocol === 'https:' ? 443 : 80
  } catch {
    return /^\d+$/.test(proxy) ? Number(proxy) : null
  }
}

/**
 * Reads tailscaled's LocalAPI over its socket: the one Unraid's container
 * integration starts inside this container, or a sidecar's, shared through a
 * volume. Reading needs no special rights. Null when there's no socket.
 */
export function tailscaleOverSocket(socketPath: string) {
  const get = (path: string) =>
    new Promise<unknown>((resolve, reject) => {
      const req = httpRequest(
        {
          socketPath,
          path,
          // tailscaled checks the Host, and expects this one.
          headers: { host: 'local-tailscaled.sock' },
          timeout: 2000,
        },
        (res) => {
          let body = ''
          res.setEncoding('utf8')
          res.on('data', (chunk: string) => {
            body += chunk
          })
          res.on('end', () => {
            if ((res.statusCode ?? 500) >= 400) return resolve(null)
            try {
              resolve(JSON.parse(body))
            } catch (err) {
              reject(err)
            }
          })
        },
      )
      req.on('timeout', () => req.destroy(new Error('tailscaled didn’t answer')))
      req.on('error', reject)
      req.end()
    })

  return async (): Promise<TailscaleStatus | null> => {
    let status: { Self?: { DNSName?: string } } | null
    try {
      status = (await get('/localapi/v0/status')) as typeof status
    } catch (err) {
      const code = (err as NodeJS.ErrnoException).code
      if (code === 'ENOENT' || code === 'ECONNREFUSED') return null
      throw err
    }
    if (!status) return null
    const dnsName = status.Self?.DNSName?.replace(/\.$/, '') || null
    const serveConfig = (await get('/localapi/v0/serve-config').catch(
      () => null,
    )) as ServeConfig | null
    return { dnsName, serveConfig }
  }
}
