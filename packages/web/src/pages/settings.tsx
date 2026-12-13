import type { DevicesResponse, HomeKitZone, Zone } from '@slipmat/shared'
import { useQuery, useQueryClient } from '@tanstack/react-query'
import { Check, Copy, Trash2 } from 'lucide-react'
import { type ReactNode, useState } from 'react'
import { BlocklistEditor } from '@/components/blocklist-editor'
import { Button } from '@/components/ui/button'
import { Card } from '@/components/ui/card'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Switch } from '@/components/ui/switch'
import { getJson, putJson, revokeDevice } from '@/lib/api'
import { type HomeKitInfo, useHomeKit } from '@/lib/use-homekit'

export function SettingsPage({ zones }: { zones: Zone[] }) {
  const homekit = useHomeKit()
  const pauseAll = useQuery({
    queryKey: ['pause-all-token'],
    queryFn: () => getJson<{ token: string }>('/api/pause-all/token'),
  })
  const muteAll = useQuery({
    queryKey: ['mute-all-token'],
    queryFn: () => getJson<{ token: string }>('/api/mute-all/token'),
  })

  return (
    <div className="flex flex-col gap-4">
      <h2 className="font-semibold text-lg">Settings</h2>

      <TimeZoneCard />

      <BlocklistEditor />

      <Card className="gap-3 p-4">
        <h3 className="font-medium text-sm">HomeKit</h3>
        {homekit.isPending ? (
          <p className="text-muted-foreground text-sm">Loading…</p>
        ) : !homekit.data?.enabled ? (
          <p className="text-muted-foreground text-sm">
            Off. Set <code className="font-mono">SLIPMAT_HOMEKIT=1</code> and restart to expose your
            presets as HomeKit switches, plus Pause All Music and Mute All switches.
          </p>
        ) : !homekit.data.running ? (
          <p className="text-destructive text-sm">
            Enabled, but the bridge failed to start — check the logs. HomeKit needs host networking
            for mDNS.
          </p>
        ) : (
          <div className="flex flex-col gap-2">
            <p className="text-muted-foreground text-sm">
              In the Home app choose “Add Accessory”, then “More options…”, and pick{' '}
              <strong>Slipmat</strong>. Enter this code when asked:
            </p>
            <p className="font-mono text-2xl tracking-wider">{homekit.data.pincode}</p>
            <p className="text-muted-foreground text-xs">
              Only presets with “Show in HomeKit” turned on appear as switches.
            </p>
          </div>
        )}
      </Card>

      {homekit.data?.running && (
        <>
          <MuteSwitchesCard zones={zones} homekit={homekit.data} />
          <VolumeDimmersCard zones={zones} homekit={homekit.data} />
        </>
      )}

      <HomeAssistantCard />

      <PairedDevicesCard />

      <Card className="gap-3 p-4">
        <h3 className="font-medium text-sm">Pause All Music webhook</h3>
        <p className="text-muted-foreground text-sm">
          Pauses every group playing music and leaves TV and line-in alone. GET or POST works.
        </p>
        {pauseAll.data && (
          <CopyableUrl value={`${window.location.origin}/api/webhooks/${pauseAll.data.token}`} />
        )}
      </Card>

      <Card className="gap-3 p-4">
        <h3 className="font-medium text-sm">Mute All webhook</h3>
        <p className="text-muted-foreground text-sm">
          Mutes every room, TV included. Add <code className="font-mono">?action=stop</code> to
          unmute them all, or <code className="font-mono">?action=toggle</code> to flip. GET or POST
          works.
        </p>
        {muteAll.data && (
          <CopyableUrl value={`${window.location.origin}/api/webhooks/${muteAll.data.token}`} />
        )}
      </Card>
    </div>
  )
}

type MqttInfo = { enabled: boolean; connected: boolean; broker: string | null }

/** MQTT is opt-in and configured by environment, so this only reports on it. */
function HomeAssistantCard() {
  const mqtt = useQuery({
    queryKey: ['mqtt'],
    queryFn: () => getJson<MqttInfo>('/api/mqtt'),
    // The broker can come and go while the page is open.
    refetchInterval: 10_000,
  })

  return (
    <Card className="gap-3 p-4">
      <h3 className="font-medium text-sm">Home Assistant</h3>
      {mqtt.isPending ? (
        <p className="text-muted-foreground text-sm">Loading…</p>
      ) : !mqtt.data?.enabled ? (
        <p className="text-muted-foreground text-sm">
          Off. Set <code className="font-mono">SLIPMAT_MQTT_URL</code> and restart to publish
          presets, Pause All, Mute All and each room's mute to Home Assistant over MQTT.
        </p>
      ) : mqtt.data.connected ? (
        <p className="text-muted-foreground text-sm">
          Connected to <span className="font-mono">{mqtt.data.broker}</span>. Slipmat appears in
          Home Assistant as a device under the MQTT integration.
        </p>
      ) : (
        <p className="text-destructive text-sm">
          Can't reach <span className="font-mono">{mqtt.data.broker}</span> — retrying in the
          background. Check the logs.
        </p>
      )}
    </Card>
  )
}

/**
 * Which rooms get their own HomeKit mute switch. Opt-in, so the Home app only
 * gains the tiles someone asked for; a scene can then mute several at once.
 */
function MuteSwitchesCard({ zones, homekit }: { zones: Zone[]; homekit: HomeKitInfo }) {
  return (
    <HomeKitRoomsCard
      title="HomeKit mute switches"
      endpoint="/api/homekit/mute-zones"
      idPrefix="mute"
      zones={zones}
      saved={homekit.muteZones}
    >
      Each room you turn on here gets a “Mute” switch in the Home app. A Mute All switch is always
      there.
    </HomeKitRoomsCard>
  )
}

/**
 * Which rooms get a HomeKit volume dimmer, so an automation can set a room to
 * a level. Opt-in for the same reason as the mute switches.
 */
function VolumeDimmersCard({ zones, homekit }: { zones: Zone[]; homekit: HomeKitInfo }) {
  return (
    <HomeKitRoomsCard
      title="HomeKit volume dimmers"
      endpoint="/api/homekit/volume-zones"
      idPrefix="volume"
      zones={zones}
      saved={homekit.volumeZones}
    >
      Each room you turn on here gets a “Volume” light in the Home app. Its brightness is the room’s
      volume and turning it off mutes the room, so a scene can set a room to a level.
    </HomeKitRoomsCard>
  )
}

/** A switch per room, saved to `endpoint` as the list of rooms turned on. */
function HomeKitRoomsCard({
  title,
  children,
  endpoint,
  idPrefix,
  zones,
  saved,
}: {
  title: string
  /** What turning a room on gives you. */
  children: ReactNode
  endpoint: string
  idPrefix: string
  zones: Zone[]
  saved: HomeKitZone[]
}) {
  const client = useQueryClient()
  const [error, setError] = useState<string | null>(null)
  const selected = new Set(saved.map((zone) => zone.zoneId))

  // Rooms that are switched on but not in the household right now still need
  // listing, or there'd be no way to turn their accessory off.
  const offline = saved.filter((zone) => !zones.some((z) => z.id === zone.zoneId))
  const rows = [
    ...zones.map((zone) => ({ id: zone.id, name: zone.name })),
    ...offline.map((zone) => ({ id: zone.zoneId, name: `${zone.zoneName} (offline)` })),
  ]

  const toggle = async (zoneId: string, on: boolean) => {
    setError(null)
    const next = new Set(selected)
    if (on) next.add(zoneId)
    else next.delete(zoneId)
    try {
      await putJson(endpoint, { zoneIds: [...next] })
      await client.invalidateQueries({ queryKey: ['homekit'] })
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Could not save the change')
    }
  }

  return (
    <Card className="gap-3 p-4">
      <h3 className="font-medium text-sm">{title}</h3>
      <p className="text-muted-foreground text-sm">{children}</p>
      <div className="flex flex-col gap-2">
        {rows.map((row) => (
          <div key={row.id} className="flex items-center justify-between gap-4">
            <Label htmlFor={`${idPrefix}-${row.id}`}>{row.name}</Label>
            <Switch
              id={`${idPrefix}-${row.id}`}
              checked={selected.has(row.id)}
              onCheckedChange={(on) => void toggle(row.id, on)}
            />
          </div>
        ))}
      </div>
      {error && <p className="text-destructive text-sm">{error}</p>}
    </Card>
  )
}

/**
 * The one zone the whole household runs on.
 *
 * It has to be the server's, because that is where a 07:30 schedule fires long
 * after every browser is closed — but the server is a container, and left to
 * itself it thinks it is in UTC. So this offers the zone of the device you are
 * reading it on, which is as close to "your time" as a shared server can get.
 */
/** Phones paired with the iOS app, which sync presets and the blocklist. */
function PairedDevicesCard() {
  const client = useQueryClient()
  const [error, setError] = useState<string | null>(null)
  const query = useQuery({
    queryKey: ['devices'],
    queryFn: () => getJson<DevicesResponse>('/api/devices'),
  })

  const revoke = async (id: string) => {
    setError(null)
    try {
      await revokeDevice(id)
      await client.invalidateQueries({ queryKey: ['devices'] })
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Could not unpair this device')
    }
  }

  const devices = query.data?.devices ?? []

  return (
    <Card className="gap-3 p-4">
      <h3 className="font-medium text-sm">Paired devices</h3>
      {query.isPending ? (
        <p className="text-muted-foreground text-sm">Loading…</p>
      ) : devices.length === 0 ? (
        <p className="text-muted-foreground text-sm">
          None yet. The Slipmat iOS app finds this server on the network and pairs from its own
          settings, then keeps presets and blocked music in sync.
        </p>
      ) : (
        <ul className="flex flex-col gap-2">
          {devices.map((device) => (
            <li key={device.id} className="flex items-center gap-2">
              <div className="flex min-w-0 flex-1 flex-col">
                <span className="truncate text-sm">{device.name}</span>
                <span className="text-muted-foreground text-xs">
                  {device.lastSeenAt
                    ? `Last seen ${formatWhen(device.lastSeenAt)}`
                    : `Paired ${formatWhen(device.createdAt)}, not seen since`}
                </span>
              </div>
              <Button
                size="icon"
                variant="ghost"
                aria-label={`Unpair ${device.name}`}
                onClick={() => revoke(device.id)}
              >
                <Trash2 className="size-4" />
              </Button>
            </li>
          ))}
        </ul>
      )}
      {error && <p className="text-destructive text-sm">{error}</p>}
    </Card>
  )
}

function formatWhen(iso: string): string {
  return new Date(iso).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' })
}

function TimeZoneCard() {
  const client = useQueryClient()
  const [error, setError] = useState<string | null>(null)
  const query = useQuery({
    queryKey: ['timezone'],
    queryFn: () => getJson<{ timeZone: string }>('/api/timezone'),
  })

  const deviceZone = Intl.DateTimeFormat().resolvedOptions().timeZone
  const serverZone = query.data?.timeZone

  const save = async (timeZone: string) => {
    setError(null)
    try {
      await putJson('/api/timezone', { timeZone })
      // Schedules, rule previews and the "times are…" line all read this.
      await client.invalidateQueries()
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Could not change the time zone')
    }
  }

  return (
    <Card className="gap-3 p-4">
      <h3 className="font-medium text-sm">Time zone</h3>
      {serverZone && (
        <p className="text-muted-foreground text-sm">
          Schedules and time-based rules are read in <strong>{serverZone}</strong>. It is{' '}
          {new Date().toLocaleTimeString('en-GB', {
            timeZone: serverZone,
            hour: '2-digit',
            minute: '2-digit',
          })}{' '}
          there now.
        </p>
      )}
      {serverZone && serverZone !== deviceZone && (
        <Button variant="outline" size="sm" className="self-start" onClick={() => save(deviceZone)}>
          Use this device's ({deviceZone})
        </Button>
      )}
      {error && <p className="text-destructive text-sm">{error}</p>}
    </Card>
  )
}

function CopyableUrl({ value }: { value: string }) {
  const [copied, setCopied] = useState(false)
  return (
    <div className="flex gap-2">
      <Input readOnly value={value} className="font-mono text-xs" />
      <Button
        variant="outline"
        size="icon"
        aria-label="Copy URL"
        onClick={() => {
          void navigator.clipboard.writeText(value)
          setCopied(true)
          setTimeout(() => setCopied(false), 1500)
        }}
      >
        {copied ? <Check className="size-4" /> : <Copy className="size-4" />}
      </Button>
    </div>
  )
}
