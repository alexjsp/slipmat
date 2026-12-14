import {
  type Preset,
  type SyncBlocklist,
  type SyncPreset,
  syncBlocklistPushSchema,
  syncDeleteQuerySchema,
  syncPresetPushSchema,
} from '@slipmat/shared'
import type { FastifyInstance } from 'fastify'
import { z } from 'zod'
import type { PresetRepository } from '../presets/repository.js'
import type { SettingsStore } from '../settings.js'
import type { SonosDriver } from '../sonos/driver.js'
import type { SourceCache } from '../sources/cache.js'
import { nothingToPlay, silentPresetError, warmSources } from './presets.js'

export type SyncRoutesDeps = {
  repo: PresetRepository
  settings: SettingsStore
  driver: SonosDriver
  cache: SourceCache
  /** Lets the HomeKit bridge and MQTT follow presets a device changed. */
  onPresetsChanged?: () => void
}

/** Stands in for a blocklist written before sync existed, so any device's copy beats it. */
const NEVER = new Date(0).toISOString()

const idParamsSchema = z.object({ id: z.string().min(1).max(200) })
const sinceQuerySchema = z.object({ since: z.string().optional() })

/**
 * Two-way sync with paired devices. Newest edit wins, by `updatedAt`; see
 * docs/IOS.md for the contract and sync/changes.ts for the counter behind the
 * cursor.
 */
export async function registerSyncRoutes(
  app: FastifyInstance,
  { repo, settings, driver, cache, onPresetsChanged }: SyncRoutesDeps,
) {
  const cursor = () => String(repo.changes.current())

  const toSyncPreset = (preset: Preset): SyncPreset => {
    const { ruleSources: _derived, sources, ...rest } = preset
    return {
      ...rest,
      sources: sources.map(({ id, kind, ref, label, position }) => ({
        id,
        kind,
        ref,
        label,
        position,
      })),
      rules: repo.rulesFor(preset.id).map(({ label, enabled, condition, effect }) => ({
        label,
        enabled,
        condition,
        effect,
      })),
    }
  }

  const syncBlocklist = (): SyncBlocklist => {
    const state = settings.blocklistState()
    return { rules: state.rules, updatedAt: state.updatedAt ?? NEVER }
  }

  /** A cursor this server could have issued, or undefined for a full sync. */
  const parseCursor = (since: string | undefined): number | undefined => {
    if (since === undefined || !/^\d+$/.test(since)) return undefined
    const value = Number(since)
    // Ahead of the counter means another server, or a database that was reset.
    return Number.isSafeInteger(value) && value <= repo.changes.current() ? value : undefined
  }

  app.get('/api/sync', async (request) => {
    const { since } = sinceQuerySchema.parse(request.query)
    const from = parseCursor(since)
    const full = from === undefined
    const after = from ?? 0

    const blocklist = settings.blocklistState()
    const blocklistChanged = full
      ? blocklist.updatedAt !== null || blocklist.rules.length > 0
      : blocklist.changeSeq > after

    return {
      cursor: cursor(),
      presets: repo.changedSince(after).map(toSyncPreset),
      deletedPresetIds: repo.deletedSince(after),
      blocklist: blocklistChanged ? syncBlocklist() : null,
      full,
    }
  })

  app.put('/api/sync/presets/:id', async (request, reply) => {
    const { id } = idParamsSchema.parse(request.params)
    const body = syncPresetPushSchema.parse(request.body)
    if (nothingToPlay(body.sources, body.rules)) {
      return reply.status(400).send(silentPresetError)
    }

    const incoming = Date.parse(body.updatedAt)
    const existing = repo.get(id)
    const tombstone = existing ? undefined : repo.tombstoneFor(id)
    // Strictly newer wins; a tie keeps what the server has. A deletion beats
    // any edit made before it.
    const applied = existing
      ? incoming > Date.parse(existing.updatedAt)
      : !tombstone || incoming > Date.parse(tombstone.deletedAt)

    if (applied) {
      // Names captured when the preset was last saved, refreshed from the live
      // system where it knows the room, so an offline room keeps its name.
      const zoneNames = new Map([
        ...(existing?.zones.map((zone) => [zone.zoneId, zone.zoneName] as const) ?? []),
        ...driver.snapshot().zones.map((zone) => [zone.id, zone.name] as const),
      ])
      const sentParty =
        typeof request.body === 'object' && request.body !== null && 'partyMode' in request.body
      const preset = repo.put(id, body, zoneNames, {
        position: body.position,
        updatedAt: new Date(incoming).toISOString(),
        ...(sentParty
          ? { party: { partyMode: body.partyMode, partyHideExplicit: body.partyHideExplicit } }
          : {}),
      })
      onPresetsChanged?.()
      void warmSources(cache, preset, repo.rulesFor(id))
    }

    const current = repo.get(id)
    return { applied, preset: current ? toSyncPreset(current) : null, cursor: cursor() }
  })

  app.delete('/api/sync/presets/:id', async (request) => {
    const { id } = idParamsSchema.parse(request.params)
    const { deletedAt } = syncDeleteQuerySchema.parse(request.query)
    const at = new Date(Date.parse(deletedAt)).toISOString()

    const existing = repo.get(id)
    if (!existing) {
      // Nothing to delete, but remember it, so a stale copy pushed by another
      // device cannot bring it back.
      repo.tombstone(id, at)
      return { applied: true, cursor: cursor() }
    }

    // An edit made after the device deleted it wins, and the device gets it back.
    if (Date.parse(at) < Date.parse(existing.updatedAt)) return { applied: false, cursor: cursor() }

    repo.delete(id, at)
    onPresetsChanged?.()
    return { applied: true, cursor: cursor() }
  })

  app.put('/api/sync/blocklist', async (request) => {
    const body = syncBlocklistPushSchema.parse(request.body)
    const incoming = Date.parse(body.updatedAt)
    const stored = settings.blocklistState().updatedAt
    const applied = stored === null || incoming > Date.parse(stored)
    if (applied) settings.setBlocklist(body.rules, new Date(incoming).toISOString())
    return { applied, blocklist: syncBlocklist(), cursor: cursor() }
  })
}
