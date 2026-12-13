import { Info, TriangleAlert } from 'lucide-react'
import { usePublicAccess } from '@/lib/public-access'
import { cn } from '@/lib/utils'

/**
 * For the host, before a party: says when guests away from home won't get in,
 * either because the public address isn't answering or because there isn't
 * one. Says nothing when all is well, and never stands in the way of starting.
 */
export function PublicAccessNotice({ className }: { className?: string }) {
  const access = usePublicAccess()
  const data = access.data
  if (!data) return null

  if (data.url && data.check.status === 'failed') {
    return (
      <p
        className={cn(
          'flex gap-2 rounded-md border border-amber-500/30 bg-amber-500/10 px-3 py-2 text-amber-700 text-xs dark:text-amber-200',
          className,
        )}
      >
        <TriangleAlert className="mt-0.5 size-3.5 shrink-0" />
        <span>
          Guests off your Wi-Fi can’t reach this right now
          {data.check.message ? `: ${data.check.message}` : '.'}
        </span>
      </p>
    )
  }

  if (!data.url) {
    return (
      <p className={cn('flex gap-2 text-muted-foreground text-xs', className)}>
        <Info className="mt-0.5 size-3.5 shrink-0" />
        <span>
          There’s no public address, so only guests on your Wi-Fi can join. Settings has more.
        </span>
      </p>
    )
  }

  return null
}
