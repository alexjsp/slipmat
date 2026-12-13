import { type BonjourAdvertiser, startBonjour } from './bonjour.js'
import { loadConfig } from './config.js'
import { createLogger } from './logger.js'
import { buildServer, companionsOf } from './server.js'

const config = loadConfig()
const logger = createLogger(config)

async function main() {
  const app = await buildServer({ config, logger })
  let bonjour: BonjourAdvertiser | undefined

  const shutdown = async (signal: string) => {
    logger.info({ signal }, 'shutting down')
    try {
      await bonjour?.stop()
      await app.close()
      process.exit(0)
    } catch (err) {
      logger.error({ err }, 'error during shutdown')
      process.exit(1)
    }
  }
  process.on('SIGTERM', () => void shutdown('SIGTERM'))
  process.on('SIGINT', () => void shutdown('SIGINT'))

  await app.listen({ host: config.host, port: config.port })
  logger.info({ host: config.host, port: config.port }, 'slipmat listening')
  const { guest, publicAccess } = companionsOf(app)
  await guest.listen({ host: config.host, port: config.guestPort })
  logger.info({ port: config.guestPort }, 'party guests welcome on the guest port')
  await publicAccess.start()

  // Started here rather than in buildServer, so tests never advertise anything.
  if (config.bonjour) {
    try {
      bonjour = await startBonjour({
        port: config.port,
        version: process.env.SLIPMAT_VERSION ?? 'dev',
        authRequired: !!config.password,
        logger,
      })
    } catch (err) {
      // Discovery is a convenience; the app can still be given an address.
      logger.error({ err }, 'could not advertise over Bonjour; continuing without it')
    }
  }
}

main().catch((err) => {
  logger.error({ err }, 'failed to start')
  process.exit(1)
})
