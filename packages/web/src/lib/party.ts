import {
  PARTY_DEVICE_HEADER,
  PARTY_INVITE_HEADER,
  type PartyEvent,
  type PartySearchResponse,
  type PartyStartInput,
  type PartyState,
  type PartyTrack,
  type PartyView,
  partyInvitePath,
} from '@slipmat/shared'
import { useCallback, useEffect, useRef, useState } from 'react'
import { ApiError } from './api'
import type { ConnectionStatus } from './system-state'

const DEVICE_KEY = 'slipmat.party.device'

/**
 * Who this browser is, as far as the party goes: not an account, just a random
 * id kept in localStorage so your votes are still yours after a reload.
 */
export function partyDeviceId(): string {
  try {
    const existing = localStorage.getItem(DEVICE_KEY)
    if (existing && /^[A-Za-z0-9_-]{8,64}$/.test(existing)) return existing
    const fresh = crypto.randomUUID().replaceAll('-', '')
    localStorage.setItem(DEVICE_KEY, fresh)
    return fresh
  } catch {
    // Private browsing can refuse storage outright. A per-tab id still lets the
    // guest vote; they just start afresh on reload.
    fallbackId ??= Math.random().toString(36).slice(2).padEnd(12, '0')
    return fallbackId
  }
}
let fallbackId: string | undefined

/**
 * The party's invite token, as this page knows it: from the link it was opened
 * with, then from each state the server sends, so a guest already in follows
 * the host to a new link. Sent on every party request: the guest port (the
 * one a tunnel puts on the internet) turns away any party request without it,
 * and the main port ignores it.
 */
let invite: string | null = null

export function partyInvite(): string | null {
  return invite
}

function adoptInvite(state: PartyState) {
  if (state.party) invite = state.party.inviteToken
}

/**
 * The invite token in a party page's address (`/party/<token>`), if any.
 * `/party/tv` is the host's TV page, not a token.
 */
export function inviteFromPath(path: string): string | null {
  const match = /^\/party\/([^/]+)\/?$/.exec(path)
  if (!match?.[1] || match[1] === 'tv') return null
  try {
    return decodeURIComponent(match[1])
  } catch {
    return null
  }
}

/**
 * The link to hand guests: the public address when Slipmat has one, so it
 * works from anywhere, and the address this page came from otherwise. With no
 * party on there's no invite, just the page that waits for one, which only
 * works on the home network.
 */
export function partyInviteUrl(state: Pick<PartyState, 'party' | 'publicUrl'>): string {
  if (!state.party) return `${window.location.origin}/party`
  return `${state.publicUrl ?? window.location.origin}${partyInvitePath(state.party.inviteToken)}`
}

/**
 * The guest port's answer to a party request whose invite it doesn't take: the
 * party ended, or the host made a new link. The main port never says it.
 */
export function isPartyOver(err: unknown): boolean {
  return err instanceof ApiError && err.status === 404
}

async function partyRequest<T>(
  method: string,
  path: string,
  body?: unknown,
  signal?: AbortSignal,
): Promise<T> {
  const headers: Record<string, string> = { [PARTY_DEVICE_HEADER]: partyDeviceId() }
  if (invite) headers[PARTY_INVITE_HEADER] = invite
  if (body !== undefined) headers['content-type'] = 'application/json'
  const res = await fetch(path, {
    method,
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
    signal,
  })
  if (!res.ok) {
    let message = res.statusText
    try {
      const parsed = (await res.json()) as { message?: string }
      if (parsed.message) message = parsed.message
    } catch {
      // Non-JSON error body; the status text will have to do.
    }
    throw new ApiError(res.status, message)
  }
  return (await res.json()) as T
}

export const partyApi = {
  get: () => partyRequest<PartyState>('GET', '/api/party'),
  vote: (trackId: string) => partyRequest<PartyState>('POST', '/api/party/votes', { trackId }),
  add: (appleMusicId: string) =>
    partyRequest<PartyState>('POST', '/api/party/tracks', { appleMusicId }),
  remove: (trackId: string) =>
    partyRequest<PartyState>('DELETE', `/api/party/tracks/${encodeURIComponent(trackId)}`),
  start: (input: PartyStartInput) => partyRequest<PartyState>('POST', '/api/party/start', input),
  end: () => partyRequest<PartyState>('POST', '/api/party/end'),
  /** A new invite link; the old one, and every QR code of it, stops working. */
  resetInvite: () => partyRequest<PartyState>('POST', '/api/party/invite'),
  search: (q: string, signal?: AbortSignal) =>
    partyRequest<PartySearchResponse>(
      'GET',
      `/api/party/search?q=${encodeURIComponent(q)}`,
      undefined,
      signal,
    ),
}

/** Flip one track's vote in place, the way the server will once it hears about it. */
function withVote(track: PartyTrack, voted: boolean): PartyTrack {
  if (track.votedByMe === voted) return track
  return { ...track, votedByMe: voted, votes: Math.max(0, track.votes + (voted ? 1 : -1)) }
}

function overlay(state: PartyState, pending: Map<string, boolean>): PartyState {
  if (!state.party || pending.size === 0) return state
  const party: PartyView = {
    ...state.party,
    upcoming: state.party.upcoming.map((track) => {
      const voted = pending.get(track.id)
      return voted === undefined ? track : withVote(track, voted)
    }),
  }
  return { ...state, party }
}

/**
 * The party as this browser sees it, live.
 *
 * Same shape as `useSystemState`: a fetch for the first paint, then the socket
 * as the source of truth, reconnecting with backoff. The socket carries this
 * device's id so `votedByMe` is about us, and stays open with no party on so
 * the page comes alive the moment one starts.
 *
 * Through the guest port, an invite that's no longer taken (the party ended,
 * or the host made a new link before this page heard about it) comes back as
 * a 404, and `ended` turns true for good: reconnecting would only be turned
 * away again.
 *
 * Votes are optimistic. A tap is held as "pending" and laid over every state
 * that arrives until the server answers it, so a broadcast that was already in
 * flight when you tapped can't flick the heart back off for a moment.
 */
export function usePartyState(
  /** The invite token from the page's address, for the guest port. */
  initialInvite: string | null = null,
) {
  const [serverState, setServerState] = useState<PartyState | null>(null)
  const [pending, setPending] = useState<Map<string, boolean>>(() => new Map())
  const [status, setStatus] = useState<ConnectionStatus>('connecting')
  const [ended, setEnded] = useState(false)
  const attemptRef = useRef(0)
  const initialInviteRef = useRef(initialInvite)

  useEffect(() => {
    let disposed = false
    let socket: WebSocket | null = null
    let reconnectTimer: ReturnType<typeof setTimeout> | undefined
    if (initialInviteRef.current) invite = initialInviteRef.current

    const receive = (next: PartyState) => {
      adoptInvite(next)
      setServerState(next)
    }

    // A fresh read before every (re)connect: it's the request that hears a
    // 404 when the invite is no longer taken, where a socket just fails.
    const refresh = (then: () => void) => {
      partyApi
        .get()
        .then((next) => {
          if (disposed) return
          receive(next)
          then()
        })
        .catch((err: unknown) => {
          if (disposed) return
          if (isPartyOver(err)) setEnded(true)
          else then()
        })
    }

    const connect = () => {
      if (disposed) return
      const protocol = window.location.protocol === 'https:' ? 'wss:' : 'ws:'
      const params = new URLSearchParams({ device: partyDeviceId() })
      if (invite) params.set('invite', invite)
      socket = new WebSocket(`${protocol}//${window.location.host}/api/party/events?${params}`)

      socket.onopen = () => {
        attemptRef.current = 0
        setStatus('open')
      }
      socket.onmessage = (event) => {
        const parsed = JSON.parse(event.data as string) as PartyEvent
        if (parsed.type === 'party') receive(parsed.state)
      }
      socket.onclose = () => {
        if (disposed) return
        setStatus('closed')
        attemptRef.current += 1
        const delay = Math.min(1000 * 2 ** (attemptRef.current - 1), 15_000)
        reconnectTimer = setTimeout(() => refresh(connect), delay)
      }
      socket.onerror = () => socket?.close()
    }

    refresh(connect)

    return () => {
      disposed = true
      if (reconnectTimer) clearTimeout(reconnectTimer)
      socket?.close()
    }
  }, [])

  const settle = useCallback((trackId: string) => {
    setPending((current) => {
      if (!current.has(trackId)) return current
      const next = new Map(current)
      next.delete(trackId)
      return next
    })
  }, [])

  const vote = useCallback(
    async (track: PartyTrack) => {
      const wanted = !(pending.get(track.id) ?? track.votedByMe)
      setPending((current) => new Map(current).set(track.id, wanted))
      try {
        const next = await partyApi.vote(track.id)
        adoptInvite(next)
        setServerState(next)
      } finally {
        settle(track.id)
      }
    },
    [pending, settle],
  )

  const setState = useCallback((next: PartyState) => {
    adoptInvite(next)
    setServerState(next)
  }, [])

  const state = serverState ? overlay(serverState, pending) : null
  return { state, status, ended, vote, setState }
}

/**
 * Where playback is now, between the server's updates.
 *
 * Anchored to the server's own `positionAt` rather than to when the message
 * arrived: a vote rebroadcasts the same position, and treating that as fresh
 * would jerk the bar backwards every time somebody tapped a heart.
 */
export function usePartyProgress(party: PartyView | null): number | null {
  const playing = party?.transportState === 'PLAYING'
  const compute = useCallback(() => {
    if (!party || party.positionSeconds === null) return null
    const elapsed = playing ? Math.max(0, (Date.now() - Date.parse(party.positionAt)) / 1000) : 0
    const position = party.positionSeconds + elapsed
    const duration = party.current?.durationSeconds
    return duration ? Math.min(position, duration) : position
  }, [party, playing])

  const [position, setPosition] = useState(compute)
  useEffect(() => {
    setPosition(compute())
    if (!playing) return
    const timer = setInterval(() => setPosition(compute()), 500)
    return () => clearInterval(timer)
  }, [compute, playing])
  return position
}

export function formatTime(seconds: number) {
  const m = Math.floor(seconds / 60)
  const s = Math.floor(seconds % 60)
  return `${m}:${s.toString().padStart(2, '0')}`
}
