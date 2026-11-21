import { CalendarClock, ListMusic, Settings, Speaker, WifiOff } from 'lucide-react'
import { useCallback, useEffect, useState } from 'react'
import { Link, Route, Switch, useLocation } from 'wouter'
import { ErrorBoundary } from '@/components/error-boundary'
import { MuteAllButton } from '@/components/mute-all-button'
import { PauseAllButton } from '@/components/pause-all-button'
import { useSystemState } from '@/lib/system-state'
import { cn } from '@/lib/utils'
import { NowPlayingPage } from '@/pages/now-playing'
import { PresetsPage } from '@/pages/presets'
import { SchedulesPage } from '@/pages/schedules'
import { SettingsPage } from '@/pages/settings'

const PAGE_LABELS: Record<string, string> = {
  '/presets': 'Presets',
  '/schedules': 'Schedules',
  '/settings': 'Settings',
}

export function App() {
  const { state, status } = useSystemState()
  const [error, setError] = useState<string | null>(null)
  const [location] = useLocation()

  const onError = useCallback((message: string) => setError(message), [])

  // Nothing to pause means the button is decoration; disable rather than hide,
  // so it doesn't shift the header around as music starts and stops.
  const anythingPlaying =
    state?.groups.some(
      (group) =>
        group.transportState === 'PLAYING' &&
        group.playbackKind !== 'tv' &&
        group.playbackKind !== 'line-in',
    ) ?? false

  // Mirrors the server's rule: offline rooms don't count either way.
  const reachableZones = state?.zones.filter((zone) => !zone.unreachable) ?? []
  const allMuted = reachableZones.length > 0 && reachableZones.every((zone) => zone.muted)

  useEffect(() => {
    if (!error) return
    const timer = setTimeout(() => setError(null), 6000)
    return () => clearTimeout(timer)
  }, [error])

  // Held back briefly so a momentary blip — or the sub-second gap on first
  // load — doesn't flash a scary message that resolves itself.
  const [showDisconnected, setShowDisconnected] = useState(false)
  useEffect(() => {
    if (status === 'open') {
      setShowDisconnected(false)
      return
    }
    const timer = setTimeout(() => setShowDisconnected(true), 2500)
    return () => clearTimeout(timer)
  }, [status])

  return (
    <div className="mx-auto flex min-h-dvh max-w-2xl flex-col">
      <header className="flex items-center justify-between gap-4 px-4 pt-4">
        <h1 className="flex items-center gap-2 font-semibold text-xl tracking-tight">
          <img src="/slipmat.svg" alt="" className="size-6 shrink-0" />
          Slipmat
        </h1>
        <div className="flex items-center gap-1">
          {/* Working is the normal case and needs no announcing; only a problem
              is worth the user's attention. */}
          {showDisconnected && (
            <span className="flex items-center gap-1.5 text-destructive text-xs">
              <WifiOff className="size-3.5" />
              Reconnecting…
            </span>
          )}
          <MuteAllButton
            allMuted={allMuted}
            disabled={reachableZones.length === 0}
            onError={onError}
          />
          <PauseAllButton
            disabled={!anythingPlaying}
            onDone={(skipped) =>
              // Say so, rather than letting it look like the button half-worked.
              skipped > 0 && setError(`Music paused. Left ${skipped} TV or line-in source playing.`)
            }
            onError={onError}
          />
        </div>
      </header>

      <nav className="flex flex-wrap gap-1 px-4 pt-3">
        <NavLink href="/" current={location} icon={<Speaker className="size-4" />}>
          Now Playing
        </NavLink>
        <NavLink href="/presets" current={location} icon={<ListMusic className="size-4" />}>
          Presets
        </NavLink>
        <NavLink href="/schedules" current={location} icon={<CalendarClock className="size-4" />}>
          Schedules
        </NavLink>
        <NavLink href="/settings" current={location} icon={<Settings className="size-4" />}>
          Settings
        </NavLink>
      </nav>

      {error && (
        <output className="mx-4 mt-3 rounded-md border border-destructive/40 bg-destructive/10 px-3 py-2 text-destructive text-sm">
          {error}
        </output>
      )}

      <main className="flex-1 p-4 pb-16">
        {!state ? (
          <p className="text-muted-foreground text-sm">Loading…</p>
        ) : !state.ready ? (
          <p className="text-muted-foreground text-sm">
            No Sonos devices found yet. Check host networking, or set <code>SLIPMAT_SEED_IP</code>.
          </p>
        ) : (
          // Per route, and keyed by location: a page that throws leaves the
          // header and navigation intact, and moving away resets it.
          <ErrorBoundary key={location} label={PAGE_LABELS[location] ?? 'This page'}>
            <Switch>
              <Route path="/presets">
                <PresetsPage zones={state.zones} onError={onError} />
              </Route>
              <Route path="/schedules">
                <SchedulesPage onError={onError} />
              </Route>
              <Route path="/settings">
                <SettingsPage zones={state.zones} />
              </Route>
              <Route>
                <NowPlayingPage state={state} onError={onError} />
              </Route>
            </Switch>
          </ErrorBoundary>
        )}
      </main>
    </div>
  )
}

function NavLink({
  href,
  current,
  icon,
  children,
}: {
  href: string
  current: string
  icon: React.ReactNode
  children: React.ReactNode
}) {
  const active = href === '/' ? current === '/' : current.startsWith(href)
  return (
    <Link
      href={href}
      className={cn(
        'flex items-center gap-1.5 rounded-md px-3 py-1.5 font-medium text-sm transition-colors',
        active
          ? 'bg-secondary text-secondary-foreground'
          : 'text-muted-foreground hover:text-foreground',
      )}
    >
      {icon}
      {children}
    </Link>
  )
}
