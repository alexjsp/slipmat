import type { MuteAllResponse, SystemState } from '@slipmat/shared'
import type { SonosDriver } from '../sonos/driver.js'
import type { SystemStateStore } from '../state/store.js'

/** Structural, for the same reason as pause-all's: request loggers fit too. */
type MinimalLogger = {
  info(obj: object, msg?: string): void
  warn(obj: object, msg?: string): void
}

export type MuteAllDeps = {
  driver: SonosDriver
  store: SystemStateStore
  logger: MinimalLogger
}

/**
 * Whether the house is silent, as far as mute goes.
 *
 * Unreachable rooms are left out: one speaker unplugged in a spare room
 * shouldn't leave the Mute All switch reading off forever. A house with nothing
 * reachable isn't "all muted" either — there's nothing to be muted.
 */
export function isEverythingMuted(state: Pick<SystemState, 'zones'>): boolean {
  const reachable = state.zones.filter((zone) => !zone.unreachable)
  return reachable.length > 0 && reachable.every((zone) => zone.muted)
}

/**
 * Mute or unmute every room.
 *
 * Unlike Pause All, this includes TV audio: mute is a speaker-level control,
 * and "mute everything" should mean everything. Unmuting is likewise total
 * rather than a restore of what was muted before — remembered state would go
 * stale the moment anyone changed a room by hand in between.
 *
 * Rooms are sent in parallel so a HomeKit scene doesn't wait on each speaker in
 * turn, and one failure doesn't stop the rest.
 */
export async function muteAll(deps: MuteAllDeps, muted: boolean): Promise<MuteAllResponse> {
  const changed: string[] = []
  const failed: string[] = []

  const pending = deps.driver.snapshot().zones.map(async (zone) => {
    if (zone.unreachable) {
      failed.push(zone.id)
      return
    }
    if (zone.muted === muted) return
    try {
      await deps.driver.setMute(zone.id, muted)
      changed.push(zone.id)
    } catch (err) {
      failed.push(zone.id)
      deps.logger.warn({ err, zoneId: zone.id, muted }, 'mute-all: zone would not change')
    }
  })
  await Promise.all(pending)

  deps.store.refresh()

  deps.logger.info(
    { muted, changed: changed.length, failed: failed.length },
    muted ? 'muted all zones' : 'unmuted all zones',
  )
  return { muted, changedZoneIds: changed, failedZoneIds: failed }
}
