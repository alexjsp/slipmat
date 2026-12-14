import { z } from 'zod'
import { isValidTimeZone } from './settings.js'

const boolish = z
  .string()
  .optional()
  .transform((v) => v === '1' || v?.toLowerCase() === 'true')

function isMqttUrl(value: string): boolean {
  try {
    const url = new URL(value)
    return (url.protocol === 'mqtt:' || url.protocol === 'mqtts:') && url.hostname !== ''
  } catch {
    return false
  }
}

/**
 * A topic we publish under. Wildcards would turn our own subscriptions into
 * someone else's, and a stray slash at either end makes an empty level that
 * Home Assistant's discovery parser won't match.
 */
const mqttTopic = z
  .string()
  .regex(
    /^[^/#+]+(\/[^/#+]+)*$/,
    'Expected a topic like slipmat, without wildcards or empty levels',
  )

const envSchema = z.object({
  SLIPMAT_HOST: z.string().default('0.0.0.0'),
  SLIPMAT_PORT: z.coerce.number().int().min(1).max(65535).default(5544),
  /**
   * The guest-only port: the party and nothing else, with everyone treated as
   * a guest. This is what a tunnel or reverse proxy puts on the internet.
   */
  SLIPMAT_GUEST_PORT: z.coerce.number().int().min(1).max(65535).default(5545),
  /**
   * Where the guest port can be reached from outside, such as
   * https://party.example.com. Unset uses Tailscale Funnel's address when
   * there is one; an address typed into Settings wins over both.
   */
  SLIPMAT_PUBLIC_URL: z
    .string()
    .url()
    .refine((value) => /^https?:\/\//.test(value), 'Expected an http:// or https:// address')
    .transform((value) => value.replace(/\/+$/, ''))
    .optional(),
  /** tailscaled's local socket, read to find a Funnel address. */
  SLIPMAT_TAILSCALE_SOCKET: z.string().default('/var/run/tailscale/tailscaled.sock'),
  SLIPMAT_DATA_DIR: z.string().default('./data'),
  SLIPMAT_LOG_LEVEL: z.enum(['trace', 'debug', 'info', 'warn', 'error']).default('info'),

  /**
   * Setting this turns authentication on. Unset means no login at all, which is
   * the default on purpose: Sonos has no auth of its own, so anything on the
   * LAN can already drive the speakers.
   */
  SLIPMAT_PASSWORD: z.string().optional(),
  SLIPMAT_SESSION_SECRET: z.string().optional(),
  /** Extra Host header values to accept, beyond localhost and private ranges. */
  SLIPMAT_ALLOWED_HOSTS: z.string().optional(),

  /** Seed a known speaker IP when SSDP discovery can't get through. */
  SLIPMAT_SEED_IP: z.string().optional(),
  /** Address the speakers should dial back into for UPnP events. */
  SLIPMAT_CALLBACK_HOST: z.string().optional(),
  /** Run against the in-memory household instead of real speakers. */
  SLIPMAT_FAKE_SONOS: boolish,
  /**
   * Allow scratch-queue expansion of streaming containers. This temporarily
   * replaces an idle speaker's queue (and restores it), so it is opt-in.
   */
  SLIPMAT_ALLOW_QUEUE_EXPANSION: boolish,
  /** Zone to borrow for expansion. Unset picks any idle zone with no queue. */
  SLIPMAT_UTILITY_ZONE: z.string().optional(),

  /**
   * IANA timezone for evaluating time-based preset rules. Explicit, because
   * "after 21:00" silently meaning UTC only surfaces in December.
   */
  SLIPMAT_TZ: z
    .string()
    // Caught here rather than on the first scheduler tick, where a typo used to
    // mean every schedule silently stopped firing.
    .refine(isValidTimeZone, {
      message: 'Unknown time zone; expected an IANA name like Europe/London',
    })
    .default(Intl.DateTimeFormat().resolvedOptions().timeZone || 'UTC'),

  /**
   * The Apple Music storefront (two-letter country code) party guests search.
   * Songs from another country's catalogue may not play on this household's
   * account, so set it to where the account is.
   */
  SLIPMAT_STOREFRONT: z
    .string()
    .regex(/^[a-zA-Z]{2}$/, 'Expected a two-letter country code like gb or us')
    .transform((value) => value.toLowerCase())
    .default('us'),

  /**
   * Advertise `_slipmat._tcp` over mDNS so the iOS app can find the server. On
   * unless set to 0 or false.
   */
  SLIPMAT_BONJOUR: z
    .string()
    .optional()
    .transform((v) => v === undefined || !['0', 'false'].includes(v.toLowerCase())),

  SLIPMAT_HOMEKIT: boolish,
  /** Unset generates one on first run and keeps it; see SettingsStore.homekitPin. */
  SLIPMAT_HOMEKIT_PIN: z
    .string()
    .regex(/^\d{3}-\d{2}-\d{3}$/, 'HomeKit PIN must look like 123-45-678')
    .optional(),
  SLIPMAT_HOMEKIT_NAME: z.string().default('Slipmat'),

  /**
   * Setting this turns the MQTT publisher on, for Home Assistant. Credentials
   * may be embedded in the URL or given separately below; the separate ones win.
   */
  SLIPMAT_MQTT_URL: z
    .string()
    .refine(isMqttUrl, { message: 'Expected an mqtt:// or mqtts:// URL, like mqtt://broker:1883' })
    .optional(),
  SLIPMAT_MQTT_USERNAME: z.string().optional(),
  SLIPMAT_MQTT_PASSWORD: z.string().optional(),
  SLIPMAT_MQTT_DISCOVERY_PREFIX: mqttTopic.default('homeassistant'),
  SLIPMAT_MQTT_BASE_TOPIC: mqttTopic.default('slipmat'),
})

export type MqttConfig = {
  /** The broker URL with any credentials taken out, so it is safe to log. */
  url: string
  username: string | undefined
  password: string | undefined
  discoveryPrefix: string
  baseTopic: string
}

export type Config = {
  host: string
  port: number
  guestPort: number
  publicUrl: string | undefined
  tailscaleSocket: string
  dataDir: string
  logLevel: 'trace' | 'debug' | 'info' | 'warn' | 'error'
  password: string | undefined
  sessionSecret: string | undefined
  allowedHosts: string[]
  seedIp: string | undefined
  callbackHost: string | undefined
  fakeSonos: boolean
  allowQueueExpansion: boolean
  utilityZoneId: string | undefined
  timeZone: string
  /** Apple Music storefront for party search. */
  storefront: string
  bonjour: boolean
  homekit: { enabled: boolean; pin: string | undefined; name: string }
  /** Undefined unless SLIPMAT_MQTT_URL is set. */
  mqtt: MqttConfig | undefined
}

export function loadConfig(env: NodeJS.ProcessEnv = process.env): Config {
  // An empty value means "not set", and has to be stripped before Zod sees it.
  //
  // A Zod `.default()` only fires when the key is *absent*, so an empty string
  // sails straight through as a real value. Docker Compose hands one over for
  // every `${VAR:-}` it interpolates, and a hand-written `.env` line like
  // `SLIPMAT_TZ=` does the same — which took the deployed instance's scheduler
  // down every 20 seconds with `Invalid time zone specified: ` and turned the
  // rules endpoint into a 500.
  const present = Object.fromEntries(
    Object.entries(env).filter(([, value]) => value !== undefined && value !== ''),
  )
  const parsed = envSchema.parse(present)
  return {
    host: parsed.SLIPMAT_HOST,
    port: parsed.SLIPMAT_PORT,
    guestPort: parsed.SLIPMAT_GUEST_PORT,
    publicUrl: parsed.SLIPMAT_PUBLIC_URL,
    tailscaleSocket: parsed.SLIPMAT_TAILSCALE_SOCKET,
    dataDir: parsed.SLIPMAT_DATA_DIR,
    logLevel: parsed.SLIPMAT_LOG_LEVEL,
    password: parsed.SLIPMAT_PASSWORD,
    sessionSecret: parsed.SLIPMAT_SESSION_SECRET,
    allowedHosts:
      parsed.SLIPMAT_ALLOWED_HOSTS?.split(',')
        // Compared against a lowercased, port-less Host, so normalise the same way.
        .map((h) => h.trim().toLowerCase().replace(/:\d+$/, ''))
        .filter(Boolean) ?? [],
    seedIp: parsed.SLIPMAT_SEED_IP,
    callbackHost: parsed.SLIPMAT_CALLBACK_HOST,
    fakeSonos: parsed.SLIPMAT_FAKE_SONOS,
    allowQueueExpansion: parsed.SLIPMAT_ALLOW_QUEUE_EXPANSION,
    utilityZoneId: parsed.SLIPMAT_UTILITY_ZONE,
    timeZone: parsed.SLIPMAT_TZ,
    storefront: parsed.SLIPMAT_STOREFRONT,
    bonjour: parsed.SLIPMAT_BONJOUR,
    homekit: {
      enabled: parsed.SLIPMAT_HOMEKIT,
      pin: parsed.SLIPMAT_HOMEKIT_PIN,
      name: parsed.SLIPMAT_HOMEKIT_NAME,
    },
    mqtt: parsed.SLIPMAT_MQTT_URL ? mqttConfig(parsed) : undefined,
  }
}

function mqttConfig(parsed: z.infer<typeof envSchema>): MqttConfig {
  // Validated above, so this parses.
  const url = new URL(parsed.SLIPMAT_MQTT_URL as string)
  const embeddedUser = url.username ? decodeURIComponent(url.username) : undefined
  const embeddedPassword = url.password ? decodeURIComponent(url.password) : undefined
  // Taken out of the URL so nothing that logs or displays it can leak them.
  url.username = ''
  url.password = ''
  return {
    url: url.toString().replace(/\/$/, ''),
    username: parsed.SLIPMAT_MQTT_USERNAME ?? embeddedUser,
    password: parsed.SLIPMAT_MQTT_PASSWORD ?? embeddedPassword,
    discoveryPrefix: parsed.SLIPMAT_MQTT_DISCOVERY_PREFIX,
    baseTopic: parsed.SLIPMAT_MQTT_BASE_TOPIC,
  }
}
