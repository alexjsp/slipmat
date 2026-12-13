import type { SystemState } from '@slipmat/shared'
import { GroupCard } from '@/components/group-card'
import { PartyBanner } from '@/components/party/party-banner'
import { usePartyState } from '@/lib/party'

export function NowPlayingPage({
  state,
  onError,
}: {
  state: SystemState
  onError: (message: string) => void
}) {
  // One party socket for the page: the banner shows the party, and while there
  // isn't one the host gets a way to start it on each card.
  const { state: partyState } = usePartyState()
  const party = partyState?.party ?? null
  const canStartParty = (partyState?.isHost ?? false) && party === null

  // Rooms doing nothing are noise; a card per idle speaker buries what's playing.
  const active = state.groups.filter((group) => group.playbackKind !== 'idle')
  const idle = state.groups.filter((group) => group.playbackKind === 'idle')

  return (
    <div className="flex flex-col gap-3">
      {partyState && party && <PartyBanner party={party} state={partyState} />}

      {active.map((group) => (
        <GroupCard
          key={group.id}
          group={group}
          zones={state.zones}
          canStartParty={canStartParty}
          onError={onError}
        />
      ))}

      {active.length === 0 && (
        <p className="py-8 text-center text-muted-foreground text-sm">Nothing playing.</p>
      )}

      {idle.length > 0 && (
        <details className="mt-2">
          <summary className="cursor-pointer text-muted-foreground text-sm">
            {idle.length} idle {idle.length === 1 ? 'room' : 'rooms'}
          </summary>
          <div className="mt-3 flex flex-col gap-3">
            {idle.map((group) => (
              <GroupCard key={group.id} group={group} zones={state.zones} onError={onError} />
            ))}
          </div>
        </details>
      )}
    </div>
  )
}
