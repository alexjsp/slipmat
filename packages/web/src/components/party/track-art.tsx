import { Music } from 'lucide-react'
import { cn } from '@/lib/utils'

/** Album art, or a quiet placeholder when there isn't any (or it fails to load). */
export function TrackArt({ src, className }: { src: string | null; className?: string }) {
  return (
    <div className={cn('relative shrink-0 overflow-hidden rounded-md bg-muted', className)}>
      <div className="absolute inset-0 flex items-center justify-center text-muted-foreground">
        <Music className="size-1/3" />
      </div>
      {src && (
        <img
          src={src}
          alt=""
          loading="lazy"
          className="relative size-full object-cover"
          // Speaker art can 404 once the track has moved on; the note behind it
          // beats a broken-image icon.
          onError={(event) => {
            event.currentTarget.style.visibility = 'hidden'
          }}
        />
      )}
    </div>
  )
}
