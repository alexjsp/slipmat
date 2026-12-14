import { randomBytes, randomUUID } from 'node:crypto'
import type {
  Preset,
  PresetInput,
  PresetRule,
  PresetRuleInput,
  PresetSource,
  PresetZone,
} from '@slipmat/shared'
import { asc, eq, gt } from 'drizzle-orm'
import type { Db, DbTx } from '../db/index.js'
import { presetRules, presetSources, presets, presetTombstones, presetZones } from '../db/schema.js'
import { ChangeCounter } from '../sync/changes.js'

export type ResolvedSourceMeta = {
  mode: string
  trackCount: number | null
  resolvedAt: string | null
  warning: string | null
}

/** A preset's server-side bookkeeping when it is written from a paired device. */
export type SyncedWrite = {
  position: number
  updatedAt: string
  /** Present only when the pushing device sent the party fields. */
  party?: { partyMode: boolean; partyHideExplicit: boolean }
}

export type PresetTombstone = { id: string; deletedAt: string }

/**
 * Every write goes through the change counter, whichever route made it, so a
 * paired device hears about edits made in the web UI as well as its own.
 */
export class PresetRepository {
  constructor(
    private readonly db: Db,
    readonly changes: ChangeCounter = new ChangeCounter(db),
  ) {}

  list(): Preset[] {
    const rows = this.db
      .select()
      .from(presets)
      .orderBy(asc(presets.position), asc(presets.name))
      .all()
    return rows.map((row) => this.hydrate(row))
  }

  get(id: string): Preset | undefined {
    const row = this.db.select().from(presets).where(eq(presets.id, id)).get()
    return row ? this.hydrate(row) : undefined
  }

  findByWebhookToken(token: string): Preset | undefined {
    const row = this.db.select().from(presets).where(eq(presets.webhookToken, token)).get()
    return row ? this.hydrate(row) : undefined
  }

  create(input: PresetInput, zoneNames: Map<string, string>): Preset {
    const id = randomUUID()
    const maxPosition = this.db.select().from(presets).all().length

    this.changes.write((tx, seq) => {
      tx.insert(presets)
        .values({
          id,
          name: input.name,
          icon: input.icon,
          color: input.color,
          shuffle: input.shuffle,
          repeatAll: input.repeatAll,
          dedupe: input.dedupe,
          pauseOthers: input.pauseOthers,
          crossfade: input.crossfade,
          shrinkAfterMinutes: input.shrink?.afterMinutes ?? null,
          shrinkKeepZoneIdsJson: input.shrink ? JSON.stringify(input.shrink.keepZoneIds) : null,
          homekitEnabled: input.homekitEnabled,
          partyMode: input.partyMode,
          partyHideExplicit: input.partyHideExplicit,
          webhookToken: newWebhookToken(),
          position: maxPosition,
          changeSeq: seq,
        })
        .run()
      this.writeChildren(tx, id, input, zoneNames)
    })

    return this.get(id)!
  }

  /**
   * Write a preset pushed from a paired device, under the device's id and
   * timestamp. Creates it if need be (clearing any tombstone, since this copy
   * has been judged newer), and otherwise keeps the server-only fields —
   * whether it is in HomeKit, and its webhook secret — as they are.
   */
  put(
    id: string,
    input: PresetInput,
    zoneNames: Map<string, string>,
    { position, updatedAt, party }: SyncedWrite,
  ): Preset {
    const existing = this.get(id)
    const fields = {
      // Only from a device that knows about party mode: an older app's push
      // would otherwise switch it off every time it saved the preset.
      ...(party ?? {}),
      name: input.name,
      icon: input.icon,
      color: input.color,
      shuffle: input.shuffle,
      repeatAll: input.repeatAll,
      dedupe: input.dedupe,
      pauseOthers: input.pauseOthers,
      crossfade: input.crossfade,
      shrinkAfterMinutes: input.shrink?.afterMinutes ?? null,
      shrinkKeepZoneIdsJson: input.shrink ? JSON.stringify(input.shrink.keepZoneIds) : null,
      position,
      updatedAt,
    }

    this.changes.write((tx, seq) => {
      if (existing) {
        tx.update(presets)
          .set({ ...fields, changeSeq: seq })
          .where(eq(presets.id, id))
          .run()
        tx.delete(presetZones).where(eq(presetZones.presetId, id)).run()
        tx.delete(presetSources).where(eq(presetSources.presetId, id)).run()
      } else {
        tx.delete(presetTombstones).where(eq(presetTombstones.id, id)).run()
        tx.insert(presets)
          .values({
            id,
            ...fields,
            homekitEnabled: input.homekitEnabled,
            partyMode: party?.partyMode ?? false,
            partyHideExplicit: party?.partyHideExplicit ?? false,
            webhookToken: newWebhookToken(),
            changeSeq: seq,
          })
          .run()
      }
      this.writeChildren(tx, id, input, zoneNames)
    })

    return this.get(id)!
  }

  update(id: string, input: PresetInput, zoneNames: Map<string, string>): Preset | undefined {
    if (!this.get(id)) return undefined

    this.changes.write((tx, seq) => {
      tx.update(presets)
        .set({
          name: input.name,
          icon: input.icon,
          color: input.color,
          shuffle: input.shuffle,
          repeatAll: input.repeatAll,
          dedupe: input.dedupe,
          pauseOthers: input.pauseOthers,
          crossfade: input.crossfade,
          shrinkAfterMinutes: input.shrink?.afterMinutes ?? null,
          shrinkKeepZoneIdsJson: input.shrink ? JSON.stringify(input.shrink.keepZoneIds) : null,
          homekitEnabled: input.homekitEnabled,
          partyMode: input.partyMode,
          partyHideExplicit: input.partyHideExplicit,
          updatedAt: new Date().toISOString(),
          changeSeq: seq,
        })
        .where(eq(presets.id, id))
        .run()

      // Zones and sources are small and order-sensitive; replacing them wholesale
      // avoids diffing headaches and keeps `position` contiguous.
      tx.delete(presetZones).where(eq(presetZones.presetId, id)).run()
      tx.delete(presetSources).where(eq(presetSources.presetId, id)).run()
      this.writeChildren(tx, id, input, zoneNames)
    })

    return this.get(id)
  }

  /** Deletes the preset and leaves a tombstone dated `deletedAt` (now, by default). */
  delete(id: string, deletedAt: string = new Date().toISOString()): boolean {
    if (!this.get(id)) return false
    this.changes.write((tx, seq) => {
      tx.delete(presets).where(eq(presets.id, id)).run()
      this.writeTombstone(tx, id, deletedAt, seq)
    })
    return true
  }

  /**
   * Records that a preset this server never had (or already deleted) is gone,
   * so an older copy pushed by another device later stays deleted. An existing
   * tombstone keeps the later of the two dates.
   */
  tombstone(id: string, deletedAt: string): void {
    const existing = this.tombstoneFor(id)
    if (existing && Date.parse(existing.deletedAt) >= Date.parse(deletedAt)) return
    this.changes.write((tx, seq) => this.writeTombstone(tx, id, deletedAt, seq))
  }

  tombstoneFor(id: string): PresetTombstone | undefined {
    const row = this.db.select().from(presetTombstones).where(eq(presetTombstones.id, id)).get()
    return row ? { id: row.id, deletedAt: row.deletedAt } : undefined
  }

  private writeTombstone(tx: DbTx, id: string, deletedAt: string, seq: number) {
    tx.insert(presetTombstones)
      .values({ id, deletedAt, changeSeq: seq })
      .onConflictDoUpdate({ target: presetTombstones.id, set: { deletedAt, changeSeq: seq } })
      .run()
  }

  /** Presets written after change `seq`; everything when it is 0. */
  changedSince(seq: number): Preset[] {
    return this.db
      .select()
      .from(presets)
      .where(seq > 0 ? gt(presets.changeSeq, seq) : undefined)
      .orderBy(asc(presets.position), asc(presets.name))
      .all()
      .map((row) => this.hydrate(row))
  }

  /** Presets deleted after change `seq`; every tombstone when it is 0. */
  deletedSince(seq: number): PresetTombstone[] {
    return this.db
      .select({ id: presetTombstones.id, deletedAt: presetTombstones.deletedAt })
      .from(presetTombstones)
      .where(seq > 0 ? gt(presetTombstones.changeSeq, seq) : undefined)
      .all()
  }

  regenerateWebhookToken(id: string): string | undefined {
    if (!this.get(id)) return undefined
    const token = newWebhookToken()
    this.changes.write((tx, seq) =>
      tx
        .update(presets)
        .set({ webhookToken: token, updatedAt: new Date().toISOString(), changeSeq: seq })
        .where(eq(presets.id, id))
        .run(),
    )
    return token
  }

  reorder(orderedIds: string[]): void {
    const updatedAt = new Date().toISOString()
    this.changes.write((tx, seq) => {
      for (const [index, id] of orderedIds.entries()) {
        tx.update(presets)
          .set({ position: index, updatedAt, changeSeq: seq })
          .where(eq(presets.id, id))
          .run()
      }
    })
  }

  private writeChildren(
    tx: DbTx,
    presetId: string,
    input: PresetInput,
    zoneNames: Map<string, string>,
  ) {
    // Exactly one coordinator: the queue lives on it, so an ambiguous or absent
    // choice would make activation non-deterministic.
    const explicit = input.zones.find((zone) => zone.isCoordinator)
    const coordinatorZoneId = explicit?.zoneId ?? input.zones[0]?.zoneId

    for (const zone of input.zones) {
      tx.insert(presetZones)
        .values({
          id: randomUUID(),
          presetId,
          zoneId: zone.zoneId,
          zoneName: zoneNames.get(zone.zoneId) ?? zone.zoneId,
          volume: zone.volume,
          isCoordinator: zone.zoneId === coordinatorZoneId,
        })
        .run()
    }

    for (const [position, source] of input.sources.entries()) {
      tx.insert(presetSources)
        .values({
          id: randomUUID(),
          presetId,
          position,
          kind: source.kind,
          ref: source.ref,
          label: source.label,
        })
        .run()
    }

    // Absent means "leave them as they are"; empty means "there are none".
    if (input.rules) this.writeRules(tx, presetId, input.rules)
  }

  private writeRules(tx: DbTx, presetId: string, rules: PresetRuleInput[]) {
    tx.delete(presetRules).where(eq(presetRules.presetId, presetId)).run()
    for (const [position, rule] of rules.entries()) {
      tx.insert(presetRules)
        .values({
          id: randomUUID(),
          presetId,
          position,
          label: rule.label,
          enabled: rule.enabled,
          conditionJson: JSON.stringify(rule.condition),
          effectJson: JSON.stringify(rule.effect),
        })
        .run()
    }
  }

  /** Rules for a preset, in the order they should be applied. */
  rulesFor(presetId: string): PresetRule[] {
    return this.db
      .select()
      .from(presetRules)
      .where(eq(presetRules.presetId, presetId))
      .orderBy(asc(presetRules.position))
      .all()
      .map((row) => ({
        id: row.id,
        presetId: row.presetId,
        position: row.position,
        label: row.label,
        enabled: row.enabled,
        condition: JSON.parse(row.conditionJson),
        effect: JSON.parse(row.effectJson),
      }))
  }

  /**
   * Replaced wholesale — rules are few, ordered, and edited as a list. They
   * sync as part of their preset, so this counts as an edit to it.
   */
  setRules(presetId: string, rules: PresetRuleInput[]): PresetRule[] {
    this.changes.write((tx, seq) => {
      this.writeRules(tx, presetId, rules)
      tx.update(presets)
        .set({ updatedAt: new Date().toISOString(), changeSeq: seq })
        .where(eq(presets.id, presetId))
        .run()
    })
    return this.rulesFor(presetId)
  }

  private hydrate(row: typeof presets.$inferSelect): Preset {
    const zones = this.db
      .select()
      .from(presetZones)
      .where(eq(presetZones.presetId, row.id))
      .all()
      .map(
        (zone): PresetZone => ({
          zoneId: zone.zoneId,
          zoneName: zone.zoneName,
          volume: zone.volume,
          isCoordinator: zone.isCoordinator,
        }),
      )

    const sources = this.db
      .select()
      .from(presetSources)
      .where(eq(presetSources.presetId, row.id))
      .orderBy(asc(presetSources.position))
      .all()
      .map(
        (source): PresetSource => ({
          id: source.id,
          kind: source.kind as PresetSource['kind'],
          ref: source.ref,
          label: source.label,
          position: source.position,
          // Filled in by the caller from the resolver cache when needed.
          resolutionMode: null,
          trackCount: null,
          resolvedAt: null,
          resolveError: null,
        }),
      )

    return {
      id: row.id,
      name: row.name,
      icon: row.icon,
      color: row.color,
      zones,
      sources,
      // Derived for display; the API fills it in from this preset's rules.
      ruleSources: [],
      shuffle: row.shuffle,
      repeatAll: row.repeatAll,
      dedupe: row.dedupe,
      pauseOthers: row.pauseOthers,
      crossfade: row.crossfade,
      shrink:
        row.shrinkAfterMinutes === null
          ? null
          : {
              afterMinutes: row.shrinkAfterMinutes,
              keepZoneIds: JSON.parse(row.shrinkKeepZoneIdsJson ?? '[]') as string[],
            },
      homekitEnabled: row.homekitEnabled,
      partyMode: row.partyMode,
      partyHideExplicit: row.partyHideExplicit,
      webhookToken: row.webhookToken,
      position: row.position,
      createdAt: row.createdAt,
      updatedAt: row.updatedAt,
    }
  }
}

/** URL-safe and long enough that guessing it isn't worth anyone's time. */
export function newWebhookToken(): string {
  return randomBytes(24).toString('base64url')
}

export function coordinatorOf(preset: Preset): PresetZone | undefined {
  return preset.zones.find((zone) => zone.isCoordinator) ?? preset.zones[0]
}

/** Find the zone that should coordinate, given who is actually reachable. */
export function pickCoordinator(
  preset: Preset,
  availableZoneIds: Set<string>,
): PresetZone | undefined {
  const preferred = coordinatorOf(preset)
  if (preferred && availableZoneIds.has(preferred.zoneId)) return preferred
  // The chosen coordinator is offline — promote any surviving member rather
  // than failing the whole preset.
  return preset.zones.find((zone) => availableZoneIds.has(zone.zoneId))
}
