import { buildTrackMetadata } from './didl.js'
import type { SonosDriver } from './driver.js'

export const APPLE_MUSIC_SID = '204'
const APPLE_MUSIC_TOKEN = 'SA_RINCON52231_X_#Svc52231-0-Token'
const SERIAL_KEY = 'apple_music_serial'

type Settings = { get(key: string): string | undefined; set(key: string, value: string): void }

/** `sn` from an Apple Music URI (`…?sid=204&flags=8232&sn=2`). */
export function appleSerialIn(uri: string | null | undefined): string | null {
  const query = uri?.split('?')[1]
  if (!query) return null
  const params = new URLSearchParams(query.replaceAll('&amp;', '&'))
  if (params.get('sid') !== APPLE_MUSIC_SID) return null
  const serial = params.get('sn')
  return serial && /^\d+$/.test(serial) ? serial : null
}

/** A catalogue song as Sonos queues it, with the metadata it needs to play and show. */
export function appleSong(
  song: {
    appleMusicId: string
    title?: string | null
    artist?: string | null
    album?: string | null
    artUrl?: string | null
  },
  serial: string,
): { uri: string; metadata: string | null } {
  const uri = `x-sonos-http:song%3a${song.appleMusicId}.mp4?sid=${APPLE_MUSIC_SID}&flags=8232&sn=${serial}`
  return {
    uri,
    metadata: buildTrackMetadata({
      uri,
      title: song.title ?? null,
      creator: song.artist ?? null,
      album: song.album ?? null,
      albumArtUri: song.artUrl ?? null,
      token: APPLE_MUSIC_TOKEN,
      parentId: '1004206calbum%3a',
    }),
  }
}

/**
 * Which Apple Music account the household plays from.
 *
 * Sonos won't queue an Apple Music song without the account's serial (`sn`)
 * in its URI, and there's no clean way to ask for it. But every Apple Music
 * URI the speakers report carries it, so it's learned from whatever plays and
 * remembered, and a Sonos favourite is read as a last resort.
 */
export class AppleMusicAccount {
  constructor(private readonly deps: { driver: SonosDriver; settings: Settings }) {}

  /** Start learning from what plays. */
  start() {
    this.deps.driver.on('change', this.watch)
    this.watch()
  }

  stop() {
    this.deps.driver.off('change', this.watch)
  }

  /** Take note of a URI that may be Apple Music. */
  saw(uri: string | null | undefined) {
    const serial = appleSerialIn(uri)
    if (serial && this.deps.settings.get(SERIAL_KEY) !== serial) {
      this.deps.settings.set(SERIAL_KEY, serial)
    }
  }

  /** The serial if it's known, without asking any speaker. */
  known(): string | null {
    return this.deps.settings.get(SERIAL_KEY) ?? null
  }

  /** The serial, looking through the Sonos favourites if nothing has played yet. */
  async serial(): Promise<string | null> {
    const known = this.known()
    if (known) return known
    const favourites = await this.deps.driver
      .browse('FV:2', { count: 200 })
      .then((page) => page.items)
      .catch(() => [])
    for (const item of favourites) this.saw(item.uri)
    return this.known()
  }

  private readonly watch = () => {
    for (const group of this.deps.driver.snapshot().groups) {
      this.saw(group.currentTrackUri)
      this.saw(group.transportUri)
    }
  }
}
