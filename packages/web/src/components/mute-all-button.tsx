import { Loader2, Volume2, VolumeX } from 'lucide-react'
import { useState } from 'react'
import { Button } from '@/components/ui/button'
import { api } from '@/lib/api'

/**
 * Mutes every room, TV included — or, once everything is muted, unmutes them
 * all. Like Pause All, no confirm: it's one tap to undo.
 */
export function MuteAllButton({
  allMuted,
  disabled,
  onError,
}: {
  allMuted: boolean
  disabled?: boolean
  onError: (message: string) => void
}) {
  const [busy, setBusy] = useState(false)
  const label = allMuted ? 'Unmute all' : 'Mute all'

  return (
    <Button
      variant="ghost"
      size="sm"
      disabled={disabled || busy}
      aria-label={allMuted ? 'Unmute every room' : 'Mute every room'}
      title={allMuted ? 'Unmute every room' : 'Mute every room, TV audio included'}
      onClick={() => {
        setBusy(true)
        api
          .muteAll(!allMuted)
          .then((result) => {
            // Say so, rather than letting it look like the button half-worked.
            const failed = result.failedZoneIds.length
            if (failed > 0) {
              onError(`${failed} ${failed === 1 ? 'room' : 'rooms'} could not be changed.`)
            }
          })
          .catch((err: Error) => onError(err.message))
          .finally(() => setBusy(false))
      }}
    >
      {busy ? (
        <Loader2 className="size-4 animate-spin" />
      ) : allMuted ? (
        <Volume2 className="size-4" />
      ) : (
        <VolumeX className="size-4" />
      )}
      {label}
    </Button>
  )
}
