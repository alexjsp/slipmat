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

/**
 * The party's invite token, on every party request made through the guest
 * port (the one a tunnel exposes to the internet). As a header, or as
 * `?invite=` where a header can't be set, as on a WebSocket.
 */
export const PARTY_INVITE_HEADER = 'x-slipmat-invite'

/** The invite link's path: `/party/<token>`. */
export function partyInvitePath(token: string): string {
  return `/party/${encodeURIComponent(token)}`
}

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
  /** Goes in the invite link; changes when the host resets the link. */
  inviteToken: z.string(),
})
export type PartyView = z.infer<typeof partyViewSchema>

export const partyStateSchema = z.object({
  party: partyViewSchema.nullable(),
  /** Gets playback controls, removal and End Party. True for everyone when no password is set. */
  isHost: z.boolean(),
  /**
   * Where guests outside the house can reach the party, when Slipmat has a
   * public address. Invites use `publicUrl + partyInvitePath(token)` then, and
   * the address the page was loaded from otherwise.
   */
  publicUrl: z.string().nullable(),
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

/** Where Slipmat's public address came from. */
export const publicUrlSourceSchema = z.enum(['settings', 'env', 'tailscale'])
export type PublicUrlSource = z.infer<typeof publicUrlSourceSchema>

/** Whether guests outside the house can reach the party, for the host. */
export const publicAccessSchema = z.object({
  /** Null when there is no public address: invites only work on the home network. */
  url: z.string().nullable(),
  source: publicUrlSourceSchema.nullable(),
  /** The port a tunnel or reverse proxy should point at. */
  guestPort: z.number().int(),
  /** The address typed into Settings, which wins over the others. */
  settingsUrl: z.string().nullable(),
  /** What Tailscale looks like from here, when it's around; for the Settings page. */
  tailscale: z
    .object({
      /** The machine's own address on the tailnet, Funnel or not. */
      url: z.string().nullable(),
      funnel: z.boolean(),
      /** Why Funnel's address isn't being used, when it isn't. */
      problem: z.string().nullable(),
    })
    .nullable(),
  check: z.object({
    status: z.enum(['ok', 'failed', 'unchecked']),
    /** Why it failed, in words for the host. */
    message: z.string().nullable(),
    checkedAt: z.string().datetime().nullable(),
  }),
})
export type PublicAccess = z.infer<typeof publicAccessSchema>

export const publicAccessInputSchema = z.object({
  /** Null or empty to clear it and go back to the configured or detected address. */
  url: z
    .string()
    .trim()
    .url()
    .refine((value) => /^https?:\/\//.test(value), 'Expected an http:// or https:// address')
    .nullable()
    .or(z.literal('').transform(() => null)),
})
export type PublicAccessInput = z.input<typeof publicAccessInputSchema>
