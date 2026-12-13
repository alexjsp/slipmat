import { useId, useState } from 'react'
import { toast } from 'sonner'
import { useLocation } from 'wouter'
import { Button } from '@/components/ui/button'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import { Switch } from '@/components/ui/switch'
import { partyApi } from '@/lib/party'
import { PublicAccessNotice } from './public-access-notice'

/**
 * Turns what a group is already playing from its queue into a party. The
 * server keeps the current song going, so this asks only for the two choices
 * that shape what guests see next.
 */
export function StartPartyDialog({
  open,
  onOpenChange,
  groupId,
  groupName,
}: {
  open: boolean
  onOpenChange: (open: boolean) => void
  groupId: string
  groupName: string
}) {
  const [, navigate] = useLocation()
  const [hideExplicit, setHideExplicit] = useState(false)
  const [shuffle, setShuffle] = useState(false)
  const [starting, setStarting] = useState(false)
  const explicitId = useId()
  const shuffleId = useId()

  const start = async () => {
    setStarting(true)
    try {
      await partyApi.start({ groupId, hideExplicit, shuffle })
      onOpenChange(false)
      navigate('/party')
    } catch (err) {
      toast.error(err instanceof Error ? err.message : 'Couldn’t start the party')
    } finally {
      setStarting(false)
    }
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="sm:max-w-sm">
        <DialogHeader>
          <DialogTitle>Start a party in {groupName}</DialogTitle>
          <DialogDescription>
            Guests vote on what plays next and add songs. The music keeps playing.
          </DialogDescription>
        </DialogHeader>
        <div className="flex flex-col gap-3">
          <label htmlFor={explicitId} className="flex items-center justify-between gap-4 text-sm">
            Hide explicit songs from guest search
            <Switch id={explicitId} checked={hideExplicit} onCheckedChange={setHideExplicit} />
          </label>
          <label htmlFor={shuffleId} className="flex items-center justify-between gap-4 text-sm">
            Shuffle what’s coming up
            <Switch id={shuffleId} checked={shuffle} onCheckedChange={setShuffle} />
          </label>
        </div>
        <PublicAccessNotice />
        <DialogFooter>
          <Button disabled={starting} onClick={() => void start()}>
            {starting ? 'Starting…' : 'Start'}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  )
}
