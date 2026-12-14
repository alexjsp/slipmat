# Slipmat for iOS

A native iOS 26+ app that controls Sonos directly and, when a Slipmat server is paired, keeps presets
and the blocklist in two-way sync with it.

## Decisions

- **Direct control, always.** The app has its own Swift UPnP layer (`SonosKit`). A server is only for
  sync, and for running presets that need timers.
- **Discovery** is Bonjour: speakers advertise `_sonos._tcp`, and the TXT record carries
  `location=http://<ip>:1400/xml/device_description.xml`, `uuid` and `hhid`. One speaker is enough;
  `ZoneGroupTopology.GetZoneGroupState` gives the rest. No multicast entitlement needed. A manual
  IP is the fallback.
- **Home screen** is Now Playing for one group. On launch: exactly one group playing → that one;
  otherwise the last group controlled in the app (preferring a playing one), else the room picker.
- **Search** is the Apple Music catalogue via MusicKit: songs, albums, playlists, artists. Tapping a
  song plays it next, and further taps stack after it in order. If the group isn't on its queue
  (radio, TV, idle) the queue is selected and playback starts.
- **Presets** match the web editor (rooms, volumes, coordinator, sources, flags, rules). They
  activate locally, front-loading the whole queue and applying dedupe and the blocklist before Play.
  Wind-down (`shrink`) needs timers, so it is only offered when a server is paired, and a preset
  that uses it is activated through the server.
- **Sync** covers presets (with rules) and the blocklist. Newest edit wins.
- **System**: App Intents (activate preset, play/pause, volume, pause all) and Control Center
  controls. No widgets or Live Activity yet.
- **Project**: `ios/Slipmat.xcodeproj` in Xcode 27.2's JSON `project.xcproj` format. Logic lives in
  the local Swift package `ios/SlipmatKit` (`SonosKit`, `SlipmatCore`) so it is tested with
  `swift test` on the Mac. Team `2G974K78BH`, bundle `com.homegrownsoftware.slipmat`, App Group
  `group.com.homegrownsoftware.slipmat`.

## Sync API (server)

All new routes accept `Authorization: Bearer <token>` in place of the session cookie.

### Pairing

- `POST /api/devices/pair` `{ name, password? }` → `{ deviceId, token }`. Public and throttled like
  login. Needs the password when `SLIPMAT_PASSWORD` is set; pairs immediately otherwise.
- `GET /api/devices` → `{ devices: [{ id, name, createdAt, lastSeenAt }] }`
- `DELETE /api/devices/:id` revokes. Web Settings lists and revokes paired devices.
- Tokens are stored hashed. `lastSeenAt` is bumped on use (at most once a minute).

### Discovery

The server advertises `_slipmat._tcp` on its port, TXT `version=<semver>`, `auth=required|none`.
Off by default in tests; `SLIPMAT_BONJOUR=0` disables it.

### Change feed

`GET /api/sync?since=<cursor>` (omit `since` for everything) →

```json
{
  "cursor": "42",
  "presets": [/* SyncPreset, changed since cursor */],
  "deletedPresetIds": [{ "id": "…", "deletedAt": "ISO" }],
  "blocklist": { "rules": [/* BlockRule */], "updatedAt": "ISO" } | null,
  "full": false
}
```

The cursor is an opaque string from a server-side monotonic change counter. Every preset write,
preset delete, rules save, reorder, token regeneration and blocklist write bumps it, from any route
(web, sync, HomeKit…). `full: true` when `since` is absent, not a number, or ahead of the server's
counter (a reset database); then `presets` is everything, `deletedPresetIds` is every tombstone, and
the client drops local presets that are absent and not dirty. `blocklist` is null in a full sync if
it has never been written.

A wrong or revoked bearer token gets 401 on any non-public route, even with no password set, so a
device notices it has been unpaired.

A **SyncPreset** is the `Preset` shape plus `rules: PresetRuleInput[]` (label, enabled, condition,
effect, in order). `ruleSources` and resolver metadata on sources may be omitted.

### Push

- `PUT /api/sync/presets/:id` body: `PresetInput` + `rules` (required) + `position` + `updatedAt`.
  Upsert with the client's id. Applied when no row exists (and no newer tombstone), or when the
  incoming `updatedAt` is strictly newer than the stored one (ties keep the server's copy); the
  stored `updatedAt` becomes the incoming one, rounded to milliseconds. Server-only fields
  (`homekitEnabled`, `webhookToken`) are kept when the row exists.
  → `{ applied: boolean, preset: SyncPreset | null, cursor }`: the current server copy, or null when
  a newer tombstone refused the push.
- `DELETE /api/sync/presets/:id?deletedAt=ISO` → tombstone when `deletedAt` ≥ stored `updatedAt`.
  → `{ applied: boolean, cursor }`
- `PUT /api/sync/blocklist` `{ rules, updatedAt }` → same last-writer-wins, `{ applied, blocklist, cursor }`.

### Realtime

`GET /api/events` emits `{ type: 'syncChanged', cursor }` whenever the change counter moves.

## How the app is put together

- `SonosKit` (`ios/SlipmatKit/Sources/SonosKit`): Bonjour discovery seeded with the speakers seen
  last launch, SOAP, GENA event subscriptions over a small NWListener HTTP server with a polling
  fallback, topology folding, and `ServiceItems` builders for Apple Music and Spotify items.
  `FakeSonosHousehold.demo()` is the in-memory house used by tests, previews and `-fake`.
- `SlipmatCore`: Codable mirrors of the shared schemas, the rules engine, blocklist matching,
  source resolution, local activation, `PresetStore` (one JSON file in the App Group container),
  and `ServerConnection` / `SyncEngine` (pairing, Keychain token, WebSocket, pull-then-push sync).
- The app (`ios/Slipmat`) is SwiftUI with an `@Observable` `AppModel`. `ios/Shared` holds code
  that also runs in the Control Center extension (`ios/SlipmatControls`): App Intents, and the
  household factory that starts a short-lived household when the app isn't running.
- Search uses MusicKit, falling back to the public iTunes Search API (same catalogue ids, no
  playlists) when MusicKit can't get a developer token: in the simulator, or until the App ID has
  the MusicKit service enabled.

### Apple Music on Sonos

Catalogue songs are enqueued as `x-sonos-http:song%3a<id>.mp4?sid=204&flags=8232&sn=<N>` with the
`SA_RINCON52231_X_#Svc52231-0-Token` descriptor; albums and playlists as `x-rincon-cpcontainer:`
containers. `sn` is read off the household's existing favourites and queues. Verified end to end
on a real S2 speaker. Details in `ServiceItems.swift`.

Spotify items learn their `sn` and account descriptor the same way (`serviceAccount(serviceID:)`),
falling back to `sn=7` and the EU region. Sonos playlists are enqueued in one call as
`file:///jffs/settings/savedqueues.rsq#<n>`, and music-library containers as
`x-rincon-playlist:<RINCON>#<id>`. The Sonos playlist form is verified on a real S2 speaker (a
50-track playlist queued in one call); the library form is untried, as the test household has no
local music library.

### Sync and lifecycle notes

- The sync cursor is stored per pairing (`device:<deviceId>`), not per server URL, and the paired
  endpoint keeps its Bonjour service name so the app follows the server to a new address.
- The app syncs whenever its WebSocket connects; a refused connection runs a sync so a revoked
  token shows as unpaired rather than offline.
- Intents run inside the app use the app's household (refreshed first), store and connection.
  From Control Center they start a one-shot household with no event subscriptions and suspend it
  when done.
- The household reports not-ready after a suspend, and the app only picks a default group again
  after a real trip to the background, once fresh state has been read.

### Running it

- `just ios-test`: the Swift package tests (fakes only).
- `just ios-run`: build and launch in the simulator against the fake household. Without
  `SLIPMAT_FAKE_SONOS=1` / `-fake` the simulator app talks to the real speakers on your network.
- First device build: open `ios/Slipmat.xcodeproj` in Xcode with your Apple account signed in, so
  automatic signing can register `com.homegrownsoftware.slipmat`, the `.controls` extension and
  the App Group. Then enable the MusicKit App Service on that App ID in the developer portal.

## Apple TV

`ios/SlipmatTV` is a tvOS app that only ever shows, never controls: the party when one is on
(its QR code, what's playing and the vote order), otherwise what a room is playing with the next
few songs in its queue. It follows the speakers itself over Bonjour, read only, and the party
through `PartySession`. On the home network the server lets it see the party without pairing;
paired (Select on the remote opens settings), it's the host. Settings also pick the room to show
whenever it plays; otherwise any playing room shows.

Against burn-in, the whole picture drifts a few points every 30 seconds and its two halves swap
sides every 3 minutes. With no party and nothing playing it lets the Apple TV sleep.

`just tv-run` launches it in the tvOS simulator against the fake household (`-noParty` for the
room screen, `-fastBurnIn` to watch the swap).

## Out of scope for now

Widgets, Live Activity, triggers in the app, time zone sync, an iOS CI job.
