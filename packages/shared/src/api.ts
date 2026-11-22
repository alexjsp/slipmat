import { z } from 'zod'

export const seekRequestSchema = z.object({ positionSeconds: z.number().min(0) })
export const volumeRequestSchema = z.object({ volume: z.number().int().min(0).max(100) })
export const muteRequestSchema = z.object({ muted: z.boolean() })

export const groupJoinRequestSchema = z.object({
  /** Zones to pull into `coordinatorZoneId`'s group. */
  zoneIds: z.array(z.string()).min(1),
  coordinatorZoneId: z.string(),
})
export const groupLeaveRequestSchema = z.object({
  zoneIds: z.array(z.string()).min(1),
})

export const pauseAllResponseSchema = z.object({
  pausedGroupIds: z.array(z.string()),
  /** Groups deliberately left alone: TV and line-in. */
  skippedGroupIds: z.array(z.string()),
})
export type PauseAllResponse = z.infer<typeof pauseAllResponseSchema>

export const muteAllRequestSchema = z.object({ muted: z.boolean() })

export const muteAllResponseSchema = z.object({
  muted: z.boolean(),
  /** Zones now in the requested state. */
  changedZoneIds: z.array(z.string()),
  /** Unreachable, or the speaker rejected the command. */
  failedZoneIds: z.array(z.string()),
})
export type MuteAllResponse = z.infer<typeof muteAllResponseSchema>

/** A room exposed to HomeKit as its own accessory: a mute switch or a volume dimmer. */
export const homekitZoneSchema = z.object({
  zoneId: z.string().min(1),
  /** Captured so the accessory keeps its name while the zone is offline. */
  zoneName: z.string().min(1),
})
export type HomeKitZone = z.infer<typeof homekitZoneSchema>
export const homekitZonesSchema = z.array(homekitZoneSchema)

/** Body of `PUT /api/homekit/mute-zones` and `PUT /api/homekit/volume-zones`. */
export const homekitZoneSelectionRequestSchema = z.object({
  zoneIds: z.array(z.string().min(1)),
})

export const loginRequestSchema = z.object({ password: z.string().min(1) })

export const apiErrorSchema = z.object({
  error: z.string(),
  message: z.string(),
  details: z.unknown().optional(),
})
export type ApiError = z.infer<typeof apiErrorSchema>
