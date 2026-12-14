import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import { Route, Switch, useLocation } from 'wouter'
import { App } from './App.tsx'
import { AuthGate } from './components/auth-gate.tsx'
import { Toaster } from './components/ui/sonner.tsx'
import { inviteFromPath } from './lib/party.ts'
import './index.css'
import { PartyPage } from './pages/party.tsx'
import { PartyTvPage } from './pages/party-tv.tsx'

// Live state arrives over the WebSocket, so polling would only add noise.
const queryClient = new QueryClient({
  defaultOptions: { queries: { refetchOnWindowFocus: false, retry: 1, staleTime: 30_000 } },
})

const root = document.getElementById('root')
if (!root) throw new Error('missing #root')

/**
 * A party page opened from an invite link sits outside the sign-in gate:
 * guests scan a QR code and have no password, and the invite in the address
 * lets them in on the server. Without one (the TV page, or the bare party
 * page), it's the host's, behind the password like the rest.
 */
function Root() {
  const [location] = useLocation()
  if (location === '/party' || location.startsWith('/party/')) {
    const party = (
      <Switch>
        <Route path="/party/tv">
          <PartyTvPage />
        </Route>
        <Route>
          <PartyPage />
        </Route>
      </Switch>
    )
    return inviteFromPath(location) ? party : <AuthGate>{party}</AuthGate>
  }
  return (
    <AuthGate>
      <App />
    </AuthGate>
  )
}

createRoot(root).render(
  <StrictMode>
    <QueryClientProvider client={queryClient}>
      <Root />
      {/* The app is dark-only (see index.html), with no theme provider to ask. */}
      <Toaster theme="dark" position="top-center" />
    </QueryClientProvider>
  </StrictMode>,
)
