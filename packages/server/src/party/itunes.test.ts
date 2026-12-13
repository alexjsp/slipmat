import { describe, expect, it } from 'vitest'
import { ITunesCatalog } from './itunes.js'

// A canned Apple: nothing here reaches the internet.
function fakeApple(known: (id: string) => boolean) {
  const asked: string[] = []
  const fetch = async (url: string) => {
    asked.push(new URL(url).searchParams.get('id') ?? '')
    const ids = (new URL(url).searchParams.get('id') ?? '').split(',').filter(known)
    const results = ids.map((id) => ({
      wrapperType: 'track',
      kind: 'song',
      trackId: Number(id),
      trackName: `Song ${id}`,
      artistName: 'Band',
      artworkUrl100: `https://is1-ssl.mzstatic.com/${id}/100x100bb.jpg`,
    }))
    return new Response(JSON.stringify({ results }), { status: 200 })
  }
  return { asked, fetch }
}

describe('ITunesCatalog.songsById', () => {
  it('asks for many songs at once, in batches, and not twice', async () => {
    const apple = fakeApple((id) => id !== '7')
    const catalog = new ITunesCatalog({ country: 'gb', fetch: apple.fetch })
    const ids = Array.from({ length: 60 }, (_, i) => String(i + 1))

    const songs = await catalog.songsById(ids)
    expect(apple.asked).toHaveLength(2)
    expect(songs.size).toBe(59)
    expect(songs.get('1')?.artUrl).toBe('https://is1-ssl.mzstatic.com/1/600x600bb.jpg')

    // Found or not, nothing is asked about again.
    await catalog.songsById(['1', '7', '61'])
    expect(apple.asked.at(-1)).toBe('61')
    expect(apple.asked).toHaveLength(3)
  })
})
