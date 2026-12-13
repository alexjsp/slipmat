import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import type { FastifyInstance } from 'fastify'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { buildGuestServer } from './guest-server.js'
import { createLogger } from './logger.js'
import type { PartyEngine } from './party/engine.js'
import type { ITunesCatalog } from './party/itunes.js'

describe('the guest port’s web app', () => {
  let webRoot: string
  let app: FastifyInstance

  beforeEach(async () => {
    webRoot = mkdtempSync(join(tmpdir(), 'slipmat-web-'))
    writeFileSync(join(webRoot, 'index.html'), '<html>party</html>')
    mkdirSync(join(webRoot, 'assets'))
    writeFileSync(join(webRoot, 'assets', 'app.js'), 'console.log(1)')
    // Only the web app is asked for here; nothing reaches the party.
    app = await buildGuestServer({
      party: { on() {}, off() {} } as unknown as PartyEngine,
      catalog: {} as ITunesCatalog,
      driver: { fetchArt: async () => ({ body: new ArrayBuffer(0), contentType: 'image/jpeg' }) },
      logger: createLogger({ logLevel: 'error' }),
      publicUrl: () => null,
      instance: 'test',
      webRoot,
    })
  })

  afterEach(async () => {
    await app.close()
    rmSync(webRoot, { recursive: true, force: true })
  })

  it('serves the party page and its files', async () => {
    const page = await app.inject({ method: 'GET', url: '/party/some-token' })
    expect(page.statusCode).toBe(200)
    expect(page.body).toContain('party')
    expect((await app.inject({ method: 'GET', url: '/assets/app.js' })).statusCode).toBe(200)
  })

  it('has no other pages', async () => {
    for (const url of ['/', '/assets', '/assets/', '/settings', '/index.html/../']) {
      const res = await app.inject({ method: 'GET', url })
      expect(res.statusCode, url).toBe(404)
    }
  })
})
