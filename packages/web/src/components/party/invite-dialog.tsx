import type { PartyState } from '@slipmat/shared'
import { Check, Copy, RefreshCw, Share } from 'lucide-react'
import { useState } from 'react'
import { toast } from 'sonner'
import { Button } from '@/components/ui/button'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import { Input } from '@/components/ui/input'
import { partyApi, partyInviteUrl } from '@/lib/party'
import { PublicAccessNotice } from './public-access-notice'
import { QrCode } from './qr-code'

export function InviteDialog({
  open,
  onOpenChange,
  state,
  onState,
}: {
  open: boolean
  onOpenChange: (open: boolean) => void
  state: PartyState
  /** The party after a new link, ahead of the socket's copy. */
  onState?: (state: PartyState) => void
}) {
  const [copied, setCopied] = useState(false)
  const [resetting, setResetting] = useState(false)
  const url = partyInviteUrl(state)
  const canShare = typeof navigator.share === 'function'

  const copy = async () => {
    try {
      await navigator.clipboard.writeText(url)
      setCopied(true)
      setTimeout(() => setCopied(false), 1500)
    } catch {
      // Clipboard access needs a secure context, which a LAN address over
      // plain http isn't. The field is selectable, so point there instead.
      toast.error('Couldn’t copy — select the address and copy it yourself')
    }
  }

  const share = () => {
    navigator.share({ title: 'Join the party', url }).catch(() => undefined)
  }

  const reset = async () => {
    setResetting(true)
    try {
      onState?.(await partyApi.resetInvite())
      toast('New link made. The old one no longer works.')
    } catch (err) {
      toast.error(err instanceof Error ? err.message : 'Couldn’t make a new link')
    } finally {
      setResetting(false)
    }
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent
        className="sm:max-w-sm"
        // Radix would focus the address field, which on a phone raises the
        // keyboard over the QR code you opened this to show someone.
        onOpenAutoFocus={(event) => {
          event.preventDefault()
          if (event.currentTarget instanceof HTMLElement) event.currentTarget.focus()
        }}
      >
        <DialogHeader>
          <DialogTitle>Invite guests</DialogTitle>
          <DialogDescription>
            {state.publicUrl
              ? 'Anyone with this link can vote on what plays next, at home or not.'
              : 'Anyone on your Wi-Fi can scan this to vote on what plays next.'}
          </DialogDescription>
        </DialogHeader>
        <QrCode value={url} className="mx-auto w-full max-w-64" />
        <div className="flex gap-2">
          <Input
            readOnly
            value={url}
            className="font-mono text-xs"
            onFocus={(event) => event.currentTarget.select()}
          />
          <Button
            variant="outline"
            size="icon"
            aria-label="Copy party link"
            onClick={() => void copy()}
          >
            {copied ? <Check className="size-4" /> : <Copy className="size-4" />}
          </Button>
          {canShare && (
            <Button variant="outline" size="icon" aria-label="Share party link" onClick={share}>
              <Share className="size-4" />
            </Button>
          )}
        </div>
        {open && <PublicAccessNotice />}
        <div className="flex items-start gap-3 border-t pt-4">
          <p className="flex-1 text-muted-foreground text-xs">
            A new link stops the old one and its QR code working. Anyone already in stays in.
          </p>
          <Button
            variant="outline"
            size="sm"
            disabled={resetting || !state.party}
            onClick={() => void reset()}
          >
            <RefreshCw className={resetting ? 'animate-spin' : undefined} />
            New link
          </Button>
        </div>
      </DialogContent>
    </Dialog>
  )
}
