import type { PartyView } from '@slipmat/shared'
import { Heart, Lock } from 'lucide-react'
import { useEffect } from 'react'
import { QrCode } from '@/components/party/qr-code'
import { TrackArt } from '@/components/party/track-art'
import { useFlip } from '@/components/party/use-flip'
import { partyInviteUrl, usePartyProgress, usePartyState } from '@/lib/party'
import { cn } from '@/lib/utils'

/** Enough to fill a TV without shrinking the type past reading from the sofa. */
const UPCOMING_SHOWN = 8

/**
 * The party on a screen across the room: a big QR code to join, what's
 * playing, and what's coming. No controls — nobody is going to tap a TV.
 *
 * Sized in viewport units throughout, so it reads the same on an iPad propped
 * on a shelf as on a 65" television.
 */
export function PartyTvPage() {
  const { state } = usePartyState()
  const party = state?.party ?? null
  const inviteUrl = partyInviteUrl(state ?? { party: null, publicUrl: null })
  useWakeLock()

  return (
    // Dark whatever the app's theme: a bright page glares across a dim room.
    <div className="dark flex h-dvh overflow-hidden bg-black text-foreground [--tv:min(1vw,1.6vh)] portrait:flex-col-reverse portrait:[--tv:1.6vw]">
      {/* Beside the queue on a landscape TV; along the bottom on an upright iPad.
          Type is sized in one unit, --tv, so it can grow for an upright screen
          where the width alone would make it too small to read. */}
      <aside className="flex w-[34vw] shrink-0 flex-col items-center justify-center gap-[2.5vh] border-white/10 border-r bg-zinc-950 p-[3vw] text-center portrait:w-full portrait:flex-row portrait:gap-[5vw] portrait:border-t portrait:border-r-0 portrait:text-left">
        <QrCode
          value={inviteUrl}
          className="w-full max-w-[44vh] p-[0.6vw] portrait:w-[22vh] portrait:shrink-0"
        />
        <div className="flex flex-col gap-[1.5vh]">
          <p className="font-semibold text-[length:calc(var(--tv)*4.2)] leading-tight tracking-tight">
            Scan to vote
          </p>
          <p className="break-all font-mono text-[length:calc(var(--tv)*1.5)] text-muted-foreground ">
            {inviteUrl.replace(/^https?:\/\//, '')}
          </p>
        </div>
      </aside>

      <main className="flex min-h-0 min-w-0 flex-1 flex-col p-[3vw]">
        {party ? <TvQueue party={party} /> : <TvIdle />}
      </main>
    </div>
  )
}

function TvIdle() {
  return (
    <div className="flex flex-1 flex-col items-center justify-center gap-[2vh] text-center">
      <p className="font-semibold text-[length:calc(var(--tv)*5)] tracking-tight">
        No party right now
      </p>
      <p className="text-[length:calc(var(--tv)*2)] text-muted-foreground">
        Scan the code — it’ll come alive when the music starts.
      </p>
    </div>
  )
}

function TvQueue({ party }: { party: PartyView }) {
  const track = party.current
  const position = usePartyProgress(party)
  const duration = track?.durationSeconds ?? null
  const progress = duration && position !== null ? Math.min(100, (position / duration) * 100) : null
  const upcoming = party.upcoming.slice(0, UPCOMING_SHOWN)
  const flip = useFlip(upcoming.map((entry) => entry.id).join(','))

  return (
    <>
      <section className="flex items-center gap-[2.5vw]">
        <TrackArt src={track?.artUrl ?? null} className="size-[26vh] rounded-xl shadow-2xl" />
        <div className="flex min-w-0 flex-1 flex-col gap-[1vh]">
          <p className="font-medium text-[length:calc(var(--tv)*1.4)] text-muted-foreground uppercase tracking-[0.2em]">
            {party.transportState === 'PLAYING' ? 'Now playing' : 'Paused'} · {party.presetName}
          </p>
          <p className="line-clamp-2 font-bold text-[length:calc(var(--tv)*4)] leading-[1.05] tracking-tight">
            {track?.title ?? 'Nothing playing'}
          </p>
          <p className="truncate text-[length:calc(var(--tv)*2.4)] text-muted-foreground">
            {track?.artist ?? ''}
          </p>
          {progress !== null && (
            <div className="mt-[1.5vh] h-[0.7vh] overflow-hidden rounded-full bg-white/15">
              <div
                key={track?.id}
                className="h-full rounded-full bg-white transition-[width] duration-500 ease-linear"
                style={{ width: `${progress}%` }}
              />
            </div>
          )}
        </div>
      </section>

      <section className="mt-[4vh] flex min-h-0 flex-1 flex-col">
        <h2 className="mb-[1.5vh] font-medium text-[length:calc(var(--tv)*1.4)] text-muted-foreground uppercase tracking-[0.2em]">
          Up next
        </h2>
        {upcoming.length === 0 ? (
          <p className="text-[length:calc(var(--tv)*2)] text-muted-foreground">
            Nothing queued yet — scan to add a song.
          </p>
        ) : (
          // Faded rather than cut off when there's more than the screen holds.
          <ol className="flex min-h-0 flex-1 flex-col gap-[1.2vh] overflow-hidden [mask-image:linear-gradient(to_bottom,black_80%,transparent)]">
            {upcoming.map((entry, index) => (
              <li
                key={entry.id}
                ref={flip(entry.id)}
                className={cn(
                  'flex items-center gap-[1.5vw] rounded-xl px-[1vw] py-[0.8vh]',
                  index === 0 && 'bg-white/5',
                )}
              >
                <span className="w-[2.5vw] shrink-0 text-right font-semibold text-[length:calc(var(--tv)*1.8)] text-muted-foreground tabular-nums">
                  {index + 1}
                </span>
                <TrackArt src={entry.artUrl} className="size-[6.5vh] rounded-lg" />
                <div className="min-w-0 flex-1">
                  <p className="truncate font-medium text-[length:calc(var(--tv)*2)] leading-tight">
                    {entry.title ?? 'Unknown track'}
                  </p>
                  <p className="truncate text-[length:calc(var(--tv)*1.5)] text-muted-foreground">
                    {entry.artist ?? ''}
                  </p>
                </div>
                {entry.locked ? (
                  <span className="flex shrink-0 items-center gap-[0.5vw] text-[length:calc(var(--tv)*1.5)] text-muted-foreground">
                    <Lock className="size-[2.4vh]" />
                    Up next
                  </span>
                ) : (
                  <span
                    className={cn(
                      'flex shrink-0 items-center gap-[0.5vw] font-semibold text-[length:calc(var(--tv)*1.8)] tabular-nums',
                      entry.votes > 0 ? 'text-rose-400' : 'text-muted-foreground/60',
                    )}
                  >
                    <Heart className={cn('size-[2.8vh]', entry.votes > 0 && 'fill-current')} />
                    {entry.votes}
                  </span>
                )}
              </li>
            ))}
          </ol>
        )}
      </section>
    </>
  )
}

/**
 * Keep the screen on. The page is meant to be left running on an iPad or TV
 * browser all evening, and a dimmed display defeats the point. Browsers drop
 * the lock whenever the page is hidden, so take it again on return.
 */
function useWakeLock() {
  useEffect(() => {
    if (!('wakeLock' in navigator)) return
    let lock: WakeLockSentinel | null = null
    let disposed = false
    const request = () => {
      if (document.visibilityState !== 'visible') return
      navigator.wakeLock
        .request('screen')
        .then((sentinel) => {
          if (disposed) void sentinel.release()
          else lock = sentinel
        })
        // Refused (no user gesture yet, low battery): the screen just sleeps.
        .catch(() => undefined)
    }
    request()
    document.addEventListener('visibilitychange', request)
    return () => {
      disposed = true
      document.removeEventListener('visibilitychange', request)
      void lock?.release()
    }
  }, [])
}
