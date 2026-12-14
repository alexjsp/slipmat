import type { PartySearchResult, PartyState, PartyTrack } from '@slipmat/shared'
import { Ban, Heart, Loader2, Plus, Search } from 'lucide-react'
import { useEffect, useState } from 'react'
import { toast } from 'sonner'
import { Input } from '@/components/ui/input'
import {
  Sheet,
  SheetContent,
  SheetDescription,
  SheetHeader,
  SheetTitle,
} from '@/components/ui/sheet'
import { partyApi } from '@/lib/party'
import { cn } from '@/lib/utils'
import { TrackArt } from './track-art'

/**
 * How long typing has to pause before we search. Generous on purpose: the
 * server allows ten searches a minute, and a query per keystroke would spend
 * them all on one song title.
 */
const DEBOUNCE_MS = 450
const MIN_QUERY = 2

export function SearchSheet({
  open,
  onOpenChange,
  upcoming,
  onAdded,
  onVote,
}: {
  open: boolean
  onOpenChange: (open: boolean) => void
  upcoming: PartyTrack[]
  onAdded: (state: PartyState) => void
  onVote: (track: PartyTrack) => Promise<void>
}) {
  const [query, setQuery] = useState('')
  const [results, setResults] = useState<PartySearchResult[] | null>(null)
  const [searching, setSearching] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [busyId, setBusyId] = useState<string | null>(null)

  useEffect(() => {
    if (!open) return
    const trimmed = query.trim()
    if (trimmed.length < MIN_QUERY) {
      setResults(null)
      setError(null)
      return
    }
    const controller = new AbortController()
    const timer = setTimeout(() => {
      setSearching(true)
      partyApi
        .search(trimmed, controller.signal)
        .then((response) => {
          setResults(response.results)
          setError(null)
        })
        .catch((err: Error) => {
          if (controller.signal.aborted) return
          // Shown in place rather than as a toast: it's about this box, and
          // the rate-limit message tells people what to do.
          setError(err.message)
        })
        .finally(() => {
          if (!controller.signal.aborted) setSearching(false)
        })
    }, DEBOUNCE_MS)
    return () => {
      clearTimeout(timer)
      controller.abort()
    }
  }, [query, open])

  const pick = async (result: PartySearchResult) => {
    if (result.blocked || busyId) return
    setBusyId(result.appleMusicId)
    try {
      const queued = result.queuedTrackId
        ? upcoming.find((track) => track.id === result.queuedTrackId)
        : undefined
      if (queued) {
        if (!queued.votedByMe) await onVote(queued)
        toast.success(`Voted for ${result.title}`)
      } else {
        onAdded(await partyApi.add(result.appleMusicId))
        toast.success(`Added ${result.title}`, { description: 'It’s in the queue with your vote.' })
      }
      onOpenChange(false)
      setQuery('')
      setResults(null)
    } catch (err) {
      toast.error(err instanceof Error ? err.message : 'Couldn’t add that song')
    } finally {
      setBusyId(null)
    }
  }

  return (
    <Sheet open={open} onOpenChange={onOpenChange}>
      <SheetContent
        side="bottom"
        className="h-[85dvh] gap-0 rounded-t-xl sm:mx-auto sm:max-w-2xl sm:border-x"
      >
        <SheetHeader className="pb-2">
          <SheetTitle>Add a song</SheetTitle>
          <SheetDescription>It joins the queue with your vote.</SheetDescription>
        </SheetHeader>
        <div className="relative mx-4 mb-3">
          <Search className="-translate-y-1/2 pointer-events-none absolute top-1/2 left-3 size-4 text-muted-foreground" />
          <Input
            type="search"
            inputMode="search"
            enterKeyHint="search"
            autoComplete="off"
            autoCorrect="off"
            placeholder="Song or artist"
            className="h-11 pl-9 text-base"
            value={query}
            onChange={(event) => setQuery(event.target.value)}
          />
        </div>

        <div className="min-h-0 flex-1 overflow-y-auto px-2 pb-[max(1rem,env(safe-area-inset-bottom))]">
          {error ? (
            <p className="px-2 py-6 text-center text-muted-foreground text-sm">{error}</p>
          ) : searching && !results ? (
            <div className="flex justify-center py-8 text-muted-foreground">
              <Loader2 className="size-5 animate-spin" />
            </div>
          ) : results === null ? (
            <p className="px-2 py-6 text-center text-muted-foreground text-sm">
              Search Apple Music for something to play.
            </p>
          ) : results.length === 0 ? (
            <p className="px-2 py-6 text-center text-muted-foreground text-sm">
              Nothing found for “{query.trim()}”.
            </p>
          ) : (
            <ul className={cn('flex flex-col', searching && 'opacity-60')}>
              {results.map((result) => (
                <li key={result.appleMusicId}>
                  <ResultRow
                    result={result}
                    queued={upcoming.find((track) => track.id === result.queuedTrackId)}
                    busy={busyId === result.appleMusicId}
                    onPick={() => void pick(result)}
                  />
                </li>
              ))}
            </ul>
          )}
        </div>
      </SheetContent>
    </Sheet>
  )
}

function ResultRow({
  result,
  queued,
  busy,
  onPick,
}: {
  result: PartySearchResult
  queued: PartyTrack | undefined
  busy: boolean
  onPick: () => void
}) {
  // Already voted for it: tapping again from search would quietly take the
  // vote back, which isn't what anyone tapping "add" means.
  const alreadyVoted = queued?.votedByMe ?? false
  const disabled = result.blocked || alreadyVoted

  return (
    <button
      type="button"
      disabled={disabled || busy}
      onClick={onPick}
      className={cn(
        'flex w-full items-center gap-3 rounded-lg px-2 py-2 text-left transition-colors',
        'hover:bg-accent active:bg-accent disabled:hover:bg-transparent',
        result.blocked && 'opacity-40',
      )}
    >
      <TrackArt src={result.artUrl} className="size-12" />
      <div className="min-w-0 flex-1">
        <p className="flex items-center gap-1.5 text-sm">
          <span className="truncate">{result.title}</span>
          {result.explicit && (
            <span
              title="Explicit"
              className="shrink-0 rounded-sm bg-muted px-1 font-semibold text-[10px] text-muted-foreground leading-4"
            >
              E
            </span>
          )}
        </p>
        <p className="truncate text-muted-foreground text-xs">
          {[result.artist, result.album].filter(Boolean).join(' — ')}
        </p>
      </div>
      <span className="flex shrink-0 items-center gap-1 text-muted-foreground text-xs">
        {busy ? (
          <Loader2 className="size-4 animate-spin" />
        ) : result.blocked ? (
          <>
            <Ban className="size-4" />
            Not allowed
          </>
        ) : result.queuedTrackId ? (
          <>
            <Heart
              className={cn('size-4', alreadyVoted && 'fill-rose-500 text-rose-500')}
              aria-hidden
            />
            {alreadyVoted ? 'Queued' : 'Queued · vote'}
          </>
        ) : (
          <Plus className="size-5 text-foreground" aria-label="Add" />
        )}
      </span>
    </button>
  )
}
