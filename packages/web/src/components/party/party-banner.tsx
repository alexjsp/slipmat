import type { PartyState, PartyView } from '@slipmat/shared'
import { PartyPopper, QrCode } from 'lucide-react'
import { useState } from 'react'
import { Link } from 'wouter'
import { Button } from '@/components/ui/button'
import { InviteDialog } from './invite-dialog'

/**
 * Tells the host a party is on, and how to get guests into it. The party view
 * lives on its own page outside the app's navigation, so without this the only
 * way there would be to know the address.
 */
export function PartyBanner({ party, state }: { party: PartyView; state: PartyState }) {
  const [inviteOpen, setInviteOpen] = useState(false)

  return (
    <>
      <section className="relative overflow-hidden rounded-xl border border-rose-500/30 bg-gradient-to-br from-rose-500/15 via-fuchsia-500/10 to-transparent p-4">
        <div className="flex items-start gap-3">
          <div className="flex size-10 shrink-0 items-center justify-center rounded-full bg-rose-500/20 text-rose-400">
            <PartyPopper className="size-5" />
          </div>
          <div className="min-w-0 flex-1">
            <p className="font-medium text-sm">
              {/* A party started on what was already playing has no preset to name. */}
              {party.presetId === null ? 'Party on' : `Party on: ${party.presetName}`}{' '}
              <span className="font-normal text-muted-foreground">in {party.groupName}</span>
            </p>
            <p className="mt-0.5 text-muted-foreground text-xs">
              Guests are voting on what plays next.
            </p>
          </div>
        </div>
        <div className="mt-3 flex gap-2">
          <Button size="sm" asChild>
            <Link href="/party">Open party</Link>
          </Button>
          <Button size="sm" variant="outline" onClick={() => setInviteOpen(true)}>
            <QrCode />
            Invite
          </Button>
        </div>
      </section>
      <InviteDialog open={inviteOpen} onOpenChange={setInviteOpen} state={state} />
    </>
  )
}
