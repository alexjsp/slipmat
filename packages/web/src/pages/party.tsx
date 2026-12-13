import { type PartyState, type PartyTrack, type PartyView, partyInvitePath } from '@slipmat/shared'
import {
  Heart,
  Lock,
  Monitor,
  PartyPopper,
  Pause,
  Play,
  Plus,
  Power,
  QrCode as QrCodeIcon,
  SkipBack,
  SkipForward,
  Smartphone,
  WifiOff,
  X,
} from 'lucide-react'
import { useEffect, useLayoutEffect, useRef, useState } from 'react'
import { toast } from 'sonner'
import { Link, useLocation } from 'wouter'
import { InviteDialog } from '@/components/party/invite-dialog'
import { SearchSheet } from '@/components/party/search-sheet'
import { TrackArt } from '@/components/party/track-art'
import { useFlip } from '@/components/party/use-flip'
import { Button } from '@/components/ui/button'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import { api } from '@/lib/api'
import {
  formatTime,
  inviteFromPath,
  partyApi,
  partyInvite,
  usePartyProgress,
  usePartyState,
} from '@/lib/party'
import type { ConnectionStatus } from '@/lib/system-state'
import { cn } from '@/lib/utils'

/**
 * The party, for guests and host alike: a now-playing screen built around the
 * queue. Lives outside the sign-in gate — guests have no password.
 *
 * Opened from an invite link (`/party/<token>`) or plain `/party` on the home
 * network. Everything it asks the server goes to `/api/party*` or `/api/art`:
 * on the guest port nothing else is there.
 */
export function PartyPage() {
  const [location, navigate] = useLocation()
  const linkInvite = inviteFromPath(location)
  const { state, status, ended, vote, setState } = usePartyState(linkInvite)
  const party = state?.party ?? null

  // When the host makes a new link, guests already in carry on with it; keep
  // the address in step so a reload, or sharing it on, still gets in.
  const liveInvite = party?.inviteToken ?? null
  useEffect(() => {
    if (linkInvite && liveInvite && liveInvite !== linkInvite) {
      navigate(partyInvitePath(liveInvite), { replace: true })
    }
  }, [linkInvite, liveInvite, navigate])

  return (
    <div className="min-h-dvh">
      <PartyHeader party={ended ? null : party} status={ended ? 'open' : status} />
      {ended ? (
        <PartyOver />
      ) : !state ? null : party ? (
        <PartyQueue
          key={party.id}
          state={state}
          party={party}
          isHost={state.isHost}
          vote={vote}
          setState={setState}
        />
      ) : (
        <NoParty isHost={state.isHost} />
      )}
    </div>
  )
}

/** iPhone or iPad, including iPadOS asking for desktop sites as a Mac. */
function isAppleMobile(): boolean {
  const ua = navigator.userAgent
  return /iPhone|iPad|iPod/.test(ua) || (/Macintosh/.test(ua) && navigator.maxTouchPoints > 1)
}

/** Hands the party to the iOS app, which joins it natively. */
function OpenInApp({ invite }: { invite: string }) {
  const href = `slipmat://party?url=${encodeURIComponent(window.location.origin)}&token=${encodeURIComponent(invite)}`
  return (
    <a
      href={href}
      title="Open in the Slipmat app"
      className="flex shrink-0 items-center gap-1 rounded-full px-2 py-1 text-muted-foreground text-xs hover:text-foreground"
    >
      <Smartphone className="size-3.5" />
      Open in app
    </a>
  )
}

function PartyHeader({ party, status }: { party: PartyView | null; status: ConnectionStatus }) {
  // Held back briefly, as in the main app, so a momentary blip doesn't flash.
  const [showDisconnected, setShowDisconnected] = useState(false)
  useEffect(() => {
    if (status === 'open') {
      setShowDisconnected(false)
      return
    }
    const timer = setTimeout(() => setShowDisconnected(true), 2500)
    return () => clearTimeout(timer)
  }, [status])

  return (
    <header className="sticky top-0 z-20 border-b bg-background/85 backdrop-blur-md">
      <div className="mx-auto flex h-14 max-w-2xl items-center gap-3 px-4">
        <img src="/slipmat.svg" alt="" className="size-6 shrink-0" />
        <div className="min-w-0 flex-1 leading-tight">
          <p className="truncate font-semibold text-sm">{party ? party.presetName : 'Slipmat'}</p>
          {party && (
            <p className="truncate text-muted-foreground text-xs">Party in {party.groupName}</p>
          )}
        </div>
        {showDisconnected ? (
          <span className="flex shrink-0 items-center gap-1.5 text-destructive text-xs">
            <WifiOff className="size-3.5" />
            Reconnecting…
          </span>
        ) : (
          party && isAppleMobile() && <OpenInApp invite={partyInvite() ?? party.inviteToken} />
        )}
      </div>
    </header>
  )
}

function NoParty({ isHost }: { isHost: boolean }) {
  return (
    <main className="mx-auto flex min-h-[calc(100dvh-3.5rem)] max-w-md flex-col items-center justify-center gap-4 px-6 text-center">
      <div className="flex size-16 items-center justify-center rounded-full bg-muted">
        <PartyPopper className="size-8 text-muted-foreground" />
      </div>
      <div className="flex flex-col gap-1.5">
        <h1 className="font-semibold text-xl tracking-tight">No party right now</h1>
        <p className="text-muted-foreground text-sm">
          Keep this page open — it’ll spring to life as soon as the music starts.
        </p>
      </div>
      <p className="flex items-center gap-2 text-muted-foreground text-xs">
        <span className="relative flex size-2">
          <span className="absolute inline-flex size-full animate-ping rounded-full bg-emerald-400 opacity-75" />
          <span className="relative inline-flex size-2 rounded-full bg-emerald-500" />
        </span>
        Waiting for the host
      </p>
      {isHost && (
        <p className="mt-4 text-muted-foreground text-xs">
          You’re the host: start one from a room playing its queue, or play a preset with Party Mode
          on.{' '}
          <Link href="/" className="underline underline-offset-2 hover:text-foreground">
            Go to Now Playing
          </Link>
        </p>
      )}
    </main>
  )
}

/** The guest port turned the invite away: the party ended, or the link changed. */
function PartyOver() {
  return (
    <main className="mx-auto flex min-h-[calc(100dvh-3.5rem)] max-w-md flex-col items-center justify-center gap-4 px-6 text-center">
      <div className="flex size-16 items-center justify-center rounded-full bg-muted">
        <PartyPopper className="size-8 text-muted-foreground" />
      </div>
      <div className="flex flex-col gap-1.5">
        <h1 className="font-semibold text-xl tracking-tight">This party’s over</h1>
        <p className="text-muted-foreground text-sm">
          Or the host has sent out a new link. If the music’s still going, ask them for it.
        </p>
      </div>
    </main>
  )
}

function PartyQueue({
  state,
  party,
  isHost,
  vote,
  setState,
}: {
  state: PartyState
  party: PartyView
  isHost: boolean
  vote: (track: PartyTrack) => Promise<void>
  setState: (state: PartyState) => void
}) {
  const [searchOpen, setSearchOpen] = useState(false)
  const [inviteOpen, setInviteOpen] = useState(false)
  const [confirmEnd, setConfirmEnd] = useState(false)
  const currentRef = useRef<HTMLDivElement>(null)

  // Open on what's playing, with the recently played tucked away above it for
  // anyone curious enough to scroll up. Once per party (the parent keys us by
  // party id), so later updates never yank the page out from under a thumb.
  useLayoutEffect(() => {
    currentRef.current?.scrollIntoView({ block: 'start' })
  }, [])

  useSnapToCurrent(currentRef, party.current?.id ?? null)

  const order = [
    ...party.played.map((track) => track.id),
    party.current?.id ?? '',
    ...party.upcoming.map((track) => track.id),
  ].join(',')
  const flip = useFlip(order)

  const onVote = (track: PartyTrack) => {
    vote(track).catch((err: Error) => toast.error(err.message))
  }

  const remove = (track: PartyTrack) => {
    partyApi
      .remove(track.id)
      .then((next) => {
        setState(next)
        toast(`Removed ${track.title ?? 'that song'}`)
      })
      .catch((err: Error) => toast.error(err.message))
  }

  const end = () => {
    partyApi
      .end()
      .then((next) => {
        setConfirmEnd(false)
        setState(next)
      })
      .catch((err: Error) => toast.error(err.message))
  }

  return (
    <main className="mx-auto max-w-2xl px-3 pb-32 sm:px-4">
      {party.played.length > 0 && (
        <section aria-label="Recently played" className="pt-4">
          <ol className="flex flex-col opacity-50">
            {party.played.map((track) => (
              <li key={track.id} ref={flip(track.id)} className="flex items-center gap-3 px-2 py-2">
                <TrackArt src={track.artUrl} className="size-10" />
                <TrackText track={track} />
              </li>
            ))}
          </ol>
        </section>
      )}

      {/* Tall enough that the page can always scroll the current track to the
          top, even when the queue below it is short. */}
      <div
        ref={currentRef}
        className="flex min-h-[calc(100dvh-3.5rem)] scroll-mt-14 flex-col gap-4 pt-4"
      >
        <NowPlaying party={party} isHost={isHost} />

        {isHost && (
          <div className="flex flex-wrap gap-2">
            <Button variant="outline" size="sm" onClick={() => setInviteOpen(true)}>
              <QrCodeIcon />
              Invite
            </Button>
            <Button variant="outline" size="sm" asChild>
              <Link href="/party/tv">
                <Monitor />
                TV mode
              </Link>
            </Button>
            <Button
              variant="outline"
              size="sm"
              className="ml-auto text-destructive hover:text-destructive"
              onClick={() => setConfirmEnd(true)}
            >
              <Power />
              End party
            </Button>
          </div>
        )}

        <section aria-label="Up next" className="flex flex-col gap-1">
          <div className="flex items-baseline justify-between px-2 pt-2">
            <h2 className="font-medium text-sm">Up next</h2>
            {party.upcoming.length > 0 && (
              <p className="text-muted-foreground text-xs">Tap a song to vote for it</p>
            )}
          </div>

          {party.upcoming.length === 0 ? (
            <p className="px-2 py-6 text-center text-muted-foreground text-sm">
              Nothing queued.{party.canAdd && ' Add a song to get things going.'}
            </p>
          ) : (
            <ol className="flex flex-col gap-1">
              {party.upcoming.map((track) => (
                <li key={track.id} ref={flip(track.id)} className="relative">
                  <UpcomingRow
                    track={track}
                    onVote={() => onVote(track)}
                    onRemove={isHost ? () => remove(track) : undefined}
                  />
                </li>
              ))}
            </ol>
          )}
        </section>
      </div>

      {party.canAdd && (
        <div className="pointer-events-none fixed inset-x-0 bottom-0 z-10 flex justify-center pb-[max(1.25rem,env(safe-area-inset-bottom))]">
          <Button
            size="lg"
            className="pointer-events-auto h-12 rounded-full px-6 shadow-black/40 shadow-lg"
            onClick={() => setSearchOpen(true)}
          >
            <Plus className="size-5" />
            Add a song
          </Button>
        </div>
      )}

      {party.canAdd && (
        <SearchSheet
          open={searchOpen}
          onOpenChange={setSearchOpen}
          upcoming={party.upcoming}
          onAdded={setState}
          onVote={vote}
        />
      )}

      {isHost && (
        <>
          <InviteDialog
            open={inviteOpen}
            onOpenChange={setInviteOpen}
            state={state}
            onState={setState}
          />
          <Dialog open={confirmEnd} onOpenChange={setConfirmEnd}>
            <DialogContent className="sm:max-w-sm">
              <DialogHeader>
                <DialogTitle>End the party?</DialogTitle>
                <DialogDescription>
                  The music keeps playing, but guests can no longer vote or add songs.
                </DialogDescription>
              </DialogHeader>
              <DialogFooter>
                <Button variant="ghost" onClick={() => setConfirmEnd(false)}>
                  Keep partying
                </Button>
                <Button variant="destructive" onClick={end}>
                  End party
                </Button>
              </DialogFooter>
            </DialogContent>
          </Dialog>
        </>
      )}
    </main>
  )
}

function TrackText({ track, className }: { track: PartyTrack; className?: string }) {
  return (
    <div className={cn('min-w-0 flex-1', className)}>
      <p className="truncate text-sm">{track.title ?? 'Unknown track'}</p>
      <p className="truncate text-muted-foreground text-xs">{track.artist ?? ' '}</p>
    </div>
  )
}

function NowPlaying({ party, isHost }: { party: PartyView; isHost: boolean }) {
  const track = party.current
  const playing = party.transportState === 'PLAYING'
  const position = usePartyProgress(party)
  const duration = track?.durationSeconds ?? null
  const progress = duration && position !== null ? Math.min(100, (position / duration) * 100) : null

  const run = (action: () => Promise<unknown>) => () => {
    action().catch((err: Error) => toast.error(err.message))
  }

  return (
    <section
      aria-label="Now playing"
      className="relative overflow-hidden rounded-xl border bg-card p-4 shadow-sm"
    >
      {/* The current cover, blurred out behind the card, so the one row that
          matters most also looks it. */}
      {track?.artUrl && (
        <img
          src={track.artUrl}
          alt=""
          aria-hidden
          className="pointer-events-none absolute inset-0 size-full scale-150 object-cover opacity-25 blur-3xl"
          onError={(event) => {
            event.currentTarget.style.display = 'none'
          }}
        />
      )}
      <div className="relative flex items-center gap-4">
        <TrackArt src={track?.artUrl ?? null} className="size-24 shadow-md sm:size-28" />
        <div className="flex min-w-0 flex-1 flex-col gap-1">
          <p className="flex items-center gap-1.5 font-medium text-[11px] text-muted-foreground uppercase tracking-wider">
            {playing && <Equaliser />}
            {playing ? 'Now playing' : 'Paused'}
          </p>
          <p className="line-clamp-2 font-semibold text-lg leading-snug">
            {track?.title ?? 'Nothing playing'}
          </p>
          {track?.artist && (
            <p className="truncate text-muted-foreground text-sm">{track.artist}</p>
          )}
        </div>
      </div>

      {progress !== null && (
        <div className="relative mt-4 flex items-center gap-2 text-muted-foreground text-xs tabular-nums">
          <span>{formatTime(position ?? 0)}</span>
          <div className="h-1 flex-1 overflow-hidden rounded-full bg-foreground/15">
            {/* Keyed by track so a new song starts the bar from empty instead of
                animating it backwards across the whole width. */}
            <div
              key={track?.id}
              className="h-full rounded-full bg-foreground transition-[width] duration-500 ease-linear"
              style={{ width: `${progress}%` }}
            />
          </div>
          <span>{formatTime(duration ?? 0)}</span>
        </div>
      )}

      {isHost && (
        <div className="relative mt-3 flex items-center justify-center gap-2">
          <Button
            size="icon-lg"
            variant="ghost"
            aria-label="Previous"
            onClick={run(() => api.previous(party.groupId))}
          >
            <SkipBack className="size-5" />
          </Button>
          <Button
            size="icon-lg"
            className="rounded-full"
            aria-label={playing ? 'Pause' : 'Play'}
            onClick={run(() => (playing ? api.pause(party.groupId) : api.play(party.groupId)))}
          >
            {playing ? <Pause className="size-5" /> : <Play className="size-5" />}
          </Button>
          <Button
            size="icon-lg"
            variant="ghost"
            aria-label="Next"
            onClick={run(() => api.next(party.groupId))}
          >
            <SkipForward className="size-5" />
          </Button>
        </div>
      )}
    </section>
  )
}

function UpcomingRow({
  track,
  onVote,
  onRemove,
}: {
  track: PartyTrack
  onVote: () => void
  onRemove?: () => void
}) {
  return (
    <div
      className={cn(
        'flex items-center rounded-lg transition-colors',
        track.votedByMe && 'bg-rose-500/10',
      )}
    >
      <button
        type="button"
        disabled={track.locked}
        onClick={onVote}
        aria-pressed={track.locked ? undefined : track.votedByMe}
        aria-label={
          track.locked
            ? `${track.title ?? 'Unknown track'}, up next`
            : `${track.votedByMe ? 'Remove your vote for' : 'Vote for'} ${track.title ?? 'this track'}`
        }
        className={cn(
          'flex min-w-0 flex-1 items-center gap-3 rounded-lg px-2 py-2 text-left',
          'transition-[background-color,transform] active:scale-[0.98] disabled:active:scale-100',
          !track.locked && 'hover:bg-accent/60',
        )}
      >
        <TrackArt src={track.artUrl} className="size-12" />
        <div className="min-w-0 flex-1">
          <p className="truncate text-sm">{track.title ?? 'Unknown track'}</p>
          <p className="truncate text-muted-foreground text-xs">
            {track.artist ?? ' '}
            {track.addedByGuest && <span className="text-muted-foreground/70"> · guest pick</span>}
          </p>
        </div>
        {track.locked ? (
          <span className="flex shrink-0 items-center gap-1 rounded-full bg-muted px-2.5 py-1 font-medium text-muted-foreground text-xs">
            <Lock className="size-3" />
            Up next
          </span>
        ) : (
          <span
            className={cn(
              'flex min-w-14 shrink-0 items-center justify-center gap-1.5 rounded-full px-2.5 py-1 font-medium text-sm tabular-nums transition-colors',
              track.votedByMe ? 'bg-rose-500 text-white' : 'bg-muted text-muted-foreground',
            )}
          >
            <Heart className={cn('size-4', track.votedByMe && 'fill-current')} />
            {track.votes}
          </span>
        )}
      </button>
      {onRemove && (
        <Button
          size="icon-sm"
          variant="ghost"
          className="mr-1 text-muted-foreground"
          aria-label={`Remove ${track.title ?? 'this track'} from the queue`}
          onClick={onRemove}
        >
          <X />
        </Button>
      )}
    </div>
  )
}

/** Three bouncing bars: the universal sign for "this one's playing". */
function Equaliser() {
  return (
    <span aria-hidden className="flex h-3 items-end gap-px">
      {[0, 0.2, 0.4].map((delay) => (
        <span
          key={delay}
          className="w-0.5 origin-bottom animate-[equaliser_0.9s_ease-in-out_infinite] rounded-full bg-current"
          style={{ animationDelay: `${delay}s`, height: '100%' }}
        />
      ))}
    </span>
  )
}

/** Come to rest this close to what's playing, and the page settles on it. */
const SNAP_DISTANCE = 64
/** When the song changes, follow it from this far away. */
const FOLLOW_DISTANCE = 160

/**
 * Settles the page on the playing song when a scroll stops close to it, as the
 * iOS app does, and follows the next song when the current one changes from
 * there. Anyone scrolled well away, to the played songs or far down the queue,
 * is left where they are.
 */
function useSnapToCurrent(ref: React.RefObject<HTMLElement | null>, currentId: string | null) {
  const offset = () => {
    const el = ref.current
    if (!el) return null
    // The sticky header's height, which the card's scroll margin leaves room for.
    const margin = Number.parseFloat(getComputedStyle(el).scrollMarginTop) || 0
    return el.getBoundingClientRect().top - margin
  }
  const settle = (within: number) => {
    const distance = offset()
    if (distance === null || Math.abs(distance) <= 1 || Math.abs(distance) >= within) return
    const reduce = window.matchMedia('(prefers-reduced-motion: reduce)').matches
    window.scrollBy({ top: distance, behavior: reduce ? 'auto' : 'smooth' })
  }
  const settleRef = useRef(settle)
  settleRef.current = settle

  useEffect(() => {
    let timer: ReturnType<typeof setTimeout> | undefined
    let touching = false
    const later = () => {
      clearTimeout(timer)
      // Not while a finger is still on the glass: it isn't done scrolling.
      if (!touching) timer = setTimeout(() => settleRef.current(SNAP_DISTANCE), 160)
    }
    const down = () => {
      touching = true
      clearTimeout(timer)
    }
    const up = () => {
      touching = false
      later()
    }
    window.addEventListener('scroll', later, { passive: true })
    window.addEventListener('touchstart', down, { passive: true })
    window.addEventListener('touchend', up, { passive: true })
    window.addEventListener('touchcancel', up, { passive: true })
    return () => {
      clearTimeout(timer)
      window.removeEventListener('scroll', later)
      window.removeEventListener('touchstart', down)
      window.removeEventListener('touchend', up)
      window.removeEventListener('touchcancel', up)
    }
  }, [])

  const previous = useRef(currentId)
  useEffect(() => {
    if (previous.current === currentId) return
    previous.current = currentId
    // After the played list has grown by a row and pushed the card down.
    requestAnimationFrame(() => settleRef.current(FOLLOW_DISTANCE))
  }, [currentId])
}
