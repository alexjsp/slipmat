import { Music } from 'lucide-react'
import { useEffect, useState } from 'react'
import { cn } from '@/lib/utils'

/**
 * Art the speaker is slow to find comes later (Slipmat keeps fetching it), so
 * ask again for a couple of minutes, less often as it goes.
 */
const RETRIES = 10

/** Album art, or a quiet placeholder when there isn't any (or it fails to load). */
export function TrackArt({ src, className }: { src: string | null; className?: string }) {
  // Starts over whenever the art changes, as it does when the row's song does.
  const [retry, setRetry] = useState({ src, attempt: 0, failed: false })
  const current = retry.src === src ? retry : { src, attempt: 0, failed: false }

  useEffect(() => {
    if (!current.failed || current.attempt >= RETRIES) return
    const timer = setTimeout(
      () => setRetry({ src: current.src, attempt: current.attempt + 1, failed: false }),
      Math.min(2000 * (current.attempt + 1), 15_000),
    )
    return () => clearTimeout(timer)
  }, [current.src, current.failed, current.attempt])

  const url =
    src && current.attempt > 0
      ? `${src}${src.includes('?') ? '&' : '?'}retry=${current.attempt}`
      : src

  return (
    <div className={cn('relative shrink-0 overflow-hidden rounded-md bg-muted', className)}>
      <div className="absolute inset-0 flex items-center justify-center text-muted-foreground">
        <Music className="size-1/3" />
      </div>
      {url && (
        <img
          key={url}
          src={url}
          alt=""
          loading="lazy"
          className="relative size-full object-cover"
          // Speaker art can 404 once the track has moved on, or still be on its
          // way; the note behind it beats a broken-image icon.
          onError={(event) => {
            event.currentTarget.style.visibility = 'hidden'
            setRetry({ ...current, failed: true })
          }}
        />
      )}
    </div>
  )
}
