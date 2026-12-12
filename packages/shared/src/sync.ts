import { z } from 'zod'
import { blocklistSchema, blockRuleSchema } from './blocklist.js'
import { presetInputSchema, presetSchema } from './presets.js'
import { presetRuleInputSchema } from './rules.js'
import { presetSourceSchema } from './sources.js'

/**
 * Two-way sync between the server and a paired device (the iOS app).
 *
 * Newest edit wins, judged by each record's `updatedAt`. The server keeps a
 * monotonic change counter that every preset and blocklist write moves, from
 * whichever route made it, and a device asks for what changed since the last
 * cursor it saw.
 */

/** A paired device, as listed in Settings. The token itself is never shown again. */
export const deviceSchema = z.object({
  id: z.string(),
  name: z.string(),
  createdAt: z.string().datetime(),
  lastSeenAt: z.string().datetime().nullable(),
})
export type Device = z.infer<typeof deviceSchema>

export const pairDeviceRequestSchema = z.object({
  name: z.string().trim().min(1).max(100),
  /** Required when the server has SLIPMAT_PASSWORD set; ignored otherwise. */
  password: z.string().optional(),
})
export type PairDeviceRequest = z.infer<typeof pairDeviceRequestSchema>

export const pairDeviceResponseSchema = z.object({
  deviceId: z.string(),
  /** Sent as `Authorization: Bearer <token>`. Shown once; only a hash is kept. */
  token: z.string(),
})
export type PairDeviceResponse = z.infer<typeof pairDeviceResponseSchema>

export const devicesResponseSchema = z.object({ devices: z.array(deviceSchema) })
export type DevicesResponse = z.infer<typeof devicesResponseSchema>

/** Sources without the resolver metadata, which is the server's own business. */
export const syncPresetSourceSchema = presetSourceSchema.pick({
  id: true,
  kind: true,
  ref: true,
  label: true,
  position: true,
})
export type SyncPresetSource = z.infer<typeof syncPresetSourceSchema>

/** A preset as the change feed carries it: the stored preset plus its rules, in order. */
export const syncPresetSchema = presetSchema.omit({ ruleSources: true, sources: true }).extend({
  sources: z.array(syncPresetSourceSchema),
  rules: z.array(presetRuleInputSchema),
})
export type SyncPreset = z.infer<typeof syncPresetSchema>

export const syncBlocklistSchema = z.object({
  rules: z.array(blockRuleSchema),
  updatedAt: z.string().datetime(),
})
export type SyncBlocklist = z.infer<typeof syncBlocklistSchema>

export const syncTombstoneSchema = z.object({
  id: z.string(),
  deletedAt: z.string().datetime(),
})
export type SyncTombstone = z.infer<typeof syncTombstoneSchema>

export const syncResponseSchema = z.object({
  /** Opaque. Send it back as `since` next time. */
  cursor: z.string(),
  presets: z.array(syncPresetSchema),
  deletedPresetIds: z.array(syncTombstoneSchema),
  /** Null when it has not changed since the cursor, or has never been set. */
  blocklist: syncBlocklistSchema.nullable(),
  /**
   * True when `since` was absent or not one this server issued. `presets` is
   * then everything, and a local preset missing from it that has no unsent
   * edits should be dropped.
   */
  full: z.boolean(),
})
export type SyncResponse = z.infer<typeof syncResponseSchema>

/**
 * A preset pushed from a device. The client owns the id and the timestamp;
 * the server keeps `homekitEnabled` and `webhookToken` of a row it already has.
 */
export const syncPresetPushSchema = presetInputSchema.and(
  z.object({
    rules: z.array(presetRuleInputSchema),
    position: z.number().int().min(0),
    updatedAt: z.string().datetime(),
  }),
)
export type SyncPresetPush = z.infer<typeof syncPresetPushSchema>

export const syncPresetPushResponseSchema = z.object({
  applied: z.boolean(),
  /** The server's copy after the push, whether or not it won. Null when it is deleted. */
  preset: syncPresetSchema.nullable(),
  cursor: z.string(),
})
export type SyncPresetPushResponse = z.infer<typeof syncPresetPushResponseSchema>

export const syncDeleteQuerySchema = z.object({ deletedAt: z.string().datetime() })

export const syncDeleteResponseSchema = z.object({ applied: z.boolean(), cursor: z.string() })
export type SyncDeleteResponse = z.infer<typeof syncDeleteResponseSchema>

export const syncBlocklistPushSchema = z.object({
  rules: blocklistSchema,
  updatedAt: z.string().datetime(),
})
export type SyncBlocklistPush = z.infer<typeof syncBlocklistPushSchema>

export const syncBlocklistPushResponseSchema = z.object({
  applied: z.boolean(),
  blocklist: syncBlocklistSchema,
  cursor: z.string(),
})
export type SyncBlocklistPushResponse = z.infer<typeof syncBlocklistPushResponseSchema>
