import { z } from 'zod'
import { transportStateSchema } from './zones.js'

/**
 * Party mode: a preset that, while it plays, lets anyone on the network vote on
 * what plays next. Everything here is per viewer — `votedByMe` and `isHost`
 * depend on who is asking — so party state travels on its own endpoints rather
 * than inside the household-wide `SystemState`.
 */

/** Sent by guests on every party request: a random id the client keeps, not an account. */
export const PARTY_DEVICE_HEADER = 'x-slipmat-device'
export const partyDeviceIdSchema = z
  .string()
  .min(8)
  .max(64)
  .regex(/^[A-Za-z0-9_-]+$/)

/** How many played tracks the party view keeps above the current one. */
export const PARTY_PLAYED_LIMIT = 5

export const partyTrackSchema = z.object({
  /** Stable for the life of the party, whatever position the track moves to. */
  id: z.string(),
  title: z.string().nullable(),
  artist: z.string().nullable(),
  album: z.string().nullable(),
  /** Already rewritten to the server's art proxy (or an Apple Music CDN URL). */
  artUrl: z.string().nullable(),
  durationSeconds: z.number().nullable(),
  votes: z.number().int().min(0),
  votedByMe: z.boolean(),
  /** Added from search during the party rather than queued by the preset. */
  addedByGuest: z.boolean(),
  /**
   * Handed to the speaker as the next song (the current one is about to end),
   * so votes can no longer move it.
   */
  locked: z.boolean(),
})
export type PartyTrack = z.infer<typeof partyTrackSchema>

export const partyViewSchema = z.object({
  id: z.string(),
  /** Null when the party was started on a queue that was already playing. */
  presetId: z.string().nullable(),
  presetName: z.string(),
  /** The coordinator zone of the group the party plays on. */
  groupId: z.string(),
  groupName: z.string(),
  transportState: transportStateSchema,
  positionSeconds: z.number().nullable(),
  /** Server time `positionSeconds` was true at; extrapolate from it while playing. */
  positionAt: z.string().datetime(),
  current: partyTrackSchema.nullable(),
  /** Oldest first, at most `PARTY_PLAYED_LIMIT`. */
  played: z.array(partyTrackSchema),
  /** In play order: most votes first, then the unvoted rest. */
  upcoming: z.array(partyTrackSchema),
  /** Guests can search and add songs (an Apple Music account is known). */
  canAdd: z.boolean(),
  hideExplicit: z.boolean(),
})
export type PartyView = z.infer<typeof partyViewSchema>

export const partyStateSchema = z.object({
  party: partyViewSchema.nullable(),
  /** Gets playback controls, removal and End Party. True for everyone when no password is set. */
  isHost: z.boolean(),
})
export type PartyState = z.infer<typeof partyStateSchema>

export const partyVoteInputSchema = z.object({ trackId: z.string().min(1) })
export type PartyVoteInput = z.infer<typeof partyVoteInputSchema>

/** Only the catalogue id: the server looks the song up itself rather than trusting a guest's metadata. */
export const partyAddInputSchema = z.object({ appleMusicId: z.string().regex(/^\d{1,20}$/) })
export type PartyAddInput = z.infer<typeof partyAddInputSchema>

/** Start a party on what a group is already playing from its queue. */
export const partyStartInputSchema = z.object({
  groupId: z.string().min(1),
  hideExplicit: z.boolean().default(false),
  shuffle: z.boolean().default(false),
})
export type PartyStartInput = z.input<typeof partyStartInputSchema>

export const partySearchResultSchema = z.object({
  appleMusicId: z.string(),
  title: z.string(),
  artist: z.string(),
  album: z.string().nullable(),
  artUrl: z.string().nullable(),
  durationSeconds: z.number().nullable(),
  explicit: z.boolean(),
  /** Caught by the blocklist: shown, but can't be added. */
  blocked: z.boolean(),
  /** Already coming up in the party: adding it votes for that track instead. */
  queuedTrackId: z.string().nullable(),
})
export type PartySearchResult = z.infer<typeof partySearchResultSchema>

export const partySearchResponseSchema = z.object({ results: z.array(partySearchResultSchema) })
export type PartySearchResponse = z.infer<typeof partySearchResponseSchema>

/** Server -> client over `/api/party/events`. Sent on connect and on every change. */
export const partyEventSchema = z.discriminatedUnion('type', [
  z.object({ type: z.literal('party'), state: partyStateSchema }),
])
export type PartyEvent = z.infer<typeof partyEventSchema>
