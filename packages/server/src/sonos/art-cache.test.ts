import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { describe, expect, it } from 'vitest'
import { type Art, ArtCache, ArtUnavailable } from './art-cache.js'

const image = (bytes = 10): Art => ({ body: new ArrayBuffer(bytes), contentType: 'image/jpeg' })

/** A speaker whose art arrives when the test says so. */
function slowSpeaker() {
  const asked: string[] = []
  const pending = new Map<string, { resolve: (art: Art) => void; reject: (err: Error) => void }>()
  return {
    asked,
    driver: {
      fetchArt: (_zone: string, path: string) =>
        new Promise<Art>((resolve, reject) => {
          asked.push(path)
          pending.set(path, { resolve, reject })
        }),
    },
    answer: (path: string, art: Art = image()) => pending.get(path)?.resolve(art),
    fail: (path: string) => pending.get(path)?.reject(new Error('404')),
  }
}

const tick = () => new Promise((resolve) => setTimeout(resolve, 0))

describe('ArtCache', () => {
  it('stops waiting for a slow speaker, and keeps the art when it comes', async () => {
    const speaker = slowSpeaker()
    const cache = new ArtCache(speaker.driver, { waitMs: 10 })
    await expect(cache.get('zone', '/a')).rejects.toEqual(new ArtUnavailable('slow'))
    speaker.answer('/a')
    await tick()
    await expect(cache.get('zone', '/a')).resolves.toMatchObject({ contentType: 'image/jpeg' })
    expect(speaker.asked).toEqual(['/a'])
  })

  it('asks the speaker once for art several people want at once', async () => {
    const speaker = slowSpeaker()
    const cache = new ArtCache(speaker.driver)
    const both = Promise.all([cache.get('zone', '/a'), cache.get('zone', '/a')])
    await tick()
    speaker.answer('/a')
    await both
    expect(speaker.asked).toEqual(['/a'])
  })

  it('remembers art the speaker hasn’t got, for a while', async () => {
    let now = 0
    const speaker = slowSpeaker()
    const cache = new ArtCache(speaker.driver, { missingForMs: 1000, now: () => now })
    const first = cache.get('zone', '/a')
    await tick()
    speaker.fail('/a')
    await expect(first).rejects.toEqual(new ArtUnavailable('missing'))
    await expect(cache.get('zone', '/a')).rejects.toEqual(new ArtUnavailable('missing'))
    expect(speaker.asked).toEqual(['/a'])

    now = 2000
    void cache.get('zone', '/a').catch(() => undefined)
    await tick()
    expect(speaker.asked).toEqual(['/a', '/a'])
  })

  it('fetches ahead a few at a time per speaker', async () => {
    const speaker = slowSpeaker()
    const cache = new ArtCache(speaker.driver, { perSpeaker: 2 })
    cache.warm(['/a', '/b', '/c'].map((path) => ({ zoneId: 'zone', path })))
    await tick()
    expect(speaker.asked).toEqual(['/a', '/b'])
    speaker.answer('/a')
    await tick()
    await tick()
    expect(speaker.asked).toEqual(['/a', '/b', '/c'])
  })

  it('lets the least recently used art go past its size limit', async () => {
    const speaker = slowSpeaker()
    const cache = new ArtCache(speaker.driver, { maxBytes: 25 })
    for (const path of ['/a', '/b', '/c']) {
      const got = cache.get('zone', path)
      await tick()
      speaker.answer(path, image(10))
      await got
    }
    void cache.get('zone', '/a').catch(() => undefined)
    await tick()
    expect(speaker.asked).toEqual(['/a', '/b', '/c', '/a'])
  })

  it('fetches what someone is waiting for before what it’s fetching ahead', async () => {
    const speaker = slowSpeaker()
    const cache = new ArtCache(speaker.driver, { perSpeaker: 1, waitMs: 1000 })
    cache.warm(['/a', '/b', '/c'].map((path) => ({ zoneId: 'zone', path })))
    await tick()
    const wanted = cache.get('zone', '/c')
    speaker.answer('/a')
    await tick()
    await tick()
    expect(speaker.asked).toEqual(['/a', '/c'])
    speaker.answer('/c')
    await expect(wanted).resolves.toBeDefined()
  })

  it('keeps art on disk, so a restart doesn’t ask the speaker again', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'slipmat-art-'))
    try {
      const speaker = slowSpeaker()
      const first = new ArtCache(speaker.driver, { dir })
      const got = first.get('zone', '/a')
      // Looked for on disk first, then asked of the speaker.
      while (!speaker.asked.includes('/a')) await tick()
      speaker.answer('/a', { body: new Uint8Array([1, 2, 3]).buffer, contentType: 'image/png' })
      await got
      await new Promise((resolve) => setTimeout(resolve, 20))

      const again = slowSpeaker()
      const art = await new ArtCache(again.driver, { dir }).get('other-zone', '/a')
      expect(art.contentType).toBe('image/png')
      expect([...new Uint8Array(art.body)]).toEqual([1, 2, 3])
      expect(again.asked).toEqual([])
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })
})
