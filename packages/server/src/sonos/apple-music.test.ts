import { beforeEach, describe, expect, it } from 'vitest'
import { AppleMusicAccount, appleSerialIn } from './apple-music.js'
import { FakeSonosDriver } from './fake-driver.js'

const KITCHEN = 'RINCON_KITCHEN01400'

function memorySettings() {
  const values = new Map<string, string>()
  return {
    get: (key: string) => values.get(key),
    set: (key: string, v: string) => values.set(key, v),
  }
}

describe('appleSerialIn', () => {
  it('reads the account serial from Apple Music URIs only', () => {
    expect(appleSerialIn('x-sonos-http:song%3a1.mp4?sid=204&flags=8232&sn=2')).toBe('2')
    expect(appleSerialIn('x-sonosapi-hls-static:song%3a1?sid=204&amp;flags=8232&amp;sn=5')).toBe(
      '5',
    )
    expect(appleSerialIn('x-sonos-spotify:spotify%3atrack%3a1?sid=9&flags=8224&sn=7')).toBeNull()
    expect(appleSerialIn(null)).toBeNull()
  })
})

describe('AppleMusicAccount', () => {
  let driver: FakeSonosDriver

  beforeEach(async () => {
    driver = new FakeSonosDriver()
    await driver.start()
  })

  it('learns the serial from whatever plays, and keeps it', async () => {
    const settings = memorySettings()
    const account = new AppleMusicAccount({ driver, settings })
    account.start()
    expect(account.known()).toBeNull()

    driver.setPlaying(
      KITCHEN,
      'x-rincon-queue:RINCON_KITCHEN01400#0',
      'x-sonos-http:song%3a42.mp4?sid=204&flags=8232&sn=3',
    )
    expect(account.known()).toBe('3')

    account.stop()
    expect(await new AppleMusicAccount({ driver, settings }).serial()).toBe('3')
  })

  it('looks through the favourites when nothing from Apple Music has played', async () => {
    driver.setBrowseResult('FV:2', [
      {
        id: 'FV:2/1',
        title: 'A favourite',
        subtitle: null,
        album: null,
        artUrl: null,
        isContainer: false,
        uri: 'x-sonos-http:song%3a7.mp4?sid=204&flags=8232&sn=4',
        metadata: null,
      },
    ])
    expect(await new AppleMusicAccount({ driver, settings: memorySettings() }).serial()).toBe('4')
  })
})
