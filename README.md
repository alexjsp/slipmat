<h1 align="center">
  <img src="packages/web/public/slipmat.svg" width="72" alt=""><br>
  Slipmat
</h1>

<p align="center">
  <strong>Self-hosted control and automation for Sonos.</strong><br>
  One tap to put the right music in the right rooms, at the right volumes.
</p>

<p align="center">
  <img src="docs/images/desktop.png" alt="Slipmat's Now Playing view in a browser, showing three rooms">
</p>

Slipmat runs on your own server and talks to your speakers directly over the local network. There's
no cloud and no Sonos account involved, and nothing leaves the house.

Its heart is **presets**. A preset groups a set of speakers, sets each one's volume, and starts a
queue shuffled together from as many playlists, albums and favourites as you like. Start one from
the web UI, from a webhook (Shortcuts, Stream Deck, Node-RED), on a schedule, or with a HomeKit
or Home Assistant switch that also shows whether it's playing.

## Everyday playback

<img src="docs/images/playback.png" alt="Now Playing and the grouping sheet on a phone">

- Every room on one screen, with artwork, transport controls and volume.
- Group and ungroup rooms, and set each speaker's volume within a group.
- **Pause all** stops the music everywhere and leaves TV audio alone.
- **Mute all** silences every room, TV included, and unmutes them all again.
- Works as well on a phone as on a desktop.

## Presets

<img src="docs/images/presets.png" alt="The preset list, the preset editor, and the rule editor">

- **Speakers and volumes**: pick the rooms, set a volume for each, and choose which one leads.
- **Many sources, one queue**: Sonos playlists, favourites and your music library, shuffled
  together, with duplicates removed.
- **Rules**: change what a preset plays by day, month or time of day. Add Christmas music in
  December, rotate through a different playlist each day, or play quieter after 9pm. The editor
  shows what the preset would play right now.
- **Starts fast**: sound begins within about a second, and the rest of the queue fills in behind it.
- **Wind down**: start in every room, then carry on in just a few.
- Optional crossfade, repeat, and pausing the rest of the house.

## Party mode

Turn on **Party Mode** for a preset and, while it plays, anyone on your Wi-Fi can open `/party` on
their phone (or the iOS app) and vote on what plays next. No login or app needed.

- **Vote by tapping**: songs with the most votes play first; ties go to whichever got there first.
  Tap again to take a vote back.
- **Add songs**: guests search Apple Music and add a song with their vote. A song that's already
  coming up just gets the vote. The blocklist applies, and explicit songs can be hidden per preset.
- **The speaker follows along**: Slipmat reorders the real Sonos queue a couple of seconds after the
  voting settles, and fixes the next song in the last few seconds of the current one. Played songs
  go to the back, and the party loops until you end it.
- **Only the host controls it**: playback, removing songs and ending the party need you signed in
  (or a paired iOS app). Without `SLIPMAT_PASSWORD` set, every guest gets those controls too.
- **Invite**: a QR code and link from the party view, and a full-screen `/party/tv` page to leave on
  a TV or tablet.

Set `SLIPMAT_STOREFRONT` to your Apple Music country so guests search the right catalogue.

### Guests outside your home

Guests on mobile data, or on a guest network that can't see your server, can join too, through a
second, guest-only port (`5545`). That port serves the party and nothing else: everyone who comes
in through it is a guest, every request needs the current party's invite link, and the link stops
working when the party ends or you make a new one. Put that port, and only that one, on the
internet, and invites use the public link automatically. Settings shows the address in use and
checks that it works.

- **Tailscale Funnel, with Docker Compose**: uncomment the `tailscale` service in
  [`compose.yml`](compose.yml) and add an auth key. Guests get a `https://slipmat.<tailnet>.ts.net`
  link and need nothing installed. Slipmat finds the address itself.
- **Tailscale, on Unraid**: with the Tailscale plugin installed, add a path to the container mapping
  `/var/run/tailscale` to `/var/run/tailscale` (read-only), so Slipmat can find the address, and run
  `tailscale funnel --bg 5545` on the server once. (Unraid's *Use Tailscale* switch for containers
  doesn't work with the host networking Slipmat needs.)
- **Your own tunnel or reverse proxy** (Cloudflare Tunnel, Caddy, nginx, …): point it at port
  `5545`, and set `SLIPMAT_PUBLIC_URL` (or the address in Settings) to where it's reachable.

Never expose port `5544` this way: that's the whole of Slipmat, including the host's controls.

## Sources and integrations

<img src="docs/images/sources.png" alt="Pasting a streaming link as a source, and the settings page">

- **Paste a link** to a Spotify or Apple Music playlist, album, artist or track.
- **Schedules** start or stop presets at set times, with sleep timers, and can pause music when the
  TV comes on.
- **Webhooks** for every preset, Pause All and Mute All, using GET or POST.
- **HomeKit**: an optional built-in bridge, with no Homebridge needed, that shows presets as
  switches in the Home app, plus a Mute All switch and an optional mute switch for each room.
  A room can also get a **volume dimmer**, a light whose brightness is the room's volume and which
  is off while it's muted, so an automation can set a level (the TV switching to the Xbox puts the
  living room at 40).
- **Home Assistant**: optional MQTT publishing with discovery, so presets, Pause All, Mute All and
  every room's mute turn up as entities with live state. See [below](#home-assistant).
- **Blocked music**: tracks, artists or albums that should never play, whichever preset queued
  them.

## Running it

### Unraid

Install **Slipmat** from Community Applications. Until it's listed there, fetch the template on the
server and pick it from **Docker → Add Container → Template**:

```sh
wget -O /boot/config/plugins/dockerMan/templates-user/my-Slipmat.xml \
  https://raw.githubusercontent.com/alexjsp/unraid-community-apps/main/templates/slipmat.xml
```

### Docker Compose

```sh
curl -O https://raw.githubusercontent.com/alexjsp/slipmat/main/compose.yml
docker compose up -d
```

Settings go in a `.env` beside it; every one is optional.

### Docker

```sh
docker run -d --name slipmat \
  --network host \
  -v /path/to/appdata/slipmat:/data \
  ghcr.io/alexjsp/slipmat:latest
```

Then open `http://<host>:5544`.

`latest` is the most recent release. To follow every change on `main` instead, use `edge`, or pin
a version such as `1.0.0` or `1.0`.

### `--network host` is required

Not a convenience — three things depend on it:

- **SSDP discovery** is multicast and doesn't cross a Docker bridge network.
- **UPnP events**: the speakers dial *back into* Slipmat's callback URL, so they need a routable
  address for it.
- **HomeKit** (if enabled) and the iOS app's discovery (`_slipmat._tcp`) advertise over mDNS.

If discovery still can't get through, set `SLIPMAT_SEED_IP` to any one speaker's IP address —
Slipmat finds the rest of the household from there.

Docker Desktop on macOS has no real host networking. Develop natively with `just dev` instead.

### Configuration

See [`.env.example`](.env.example) for the full list. The ones that matter:

| Variable | Default | Notes |
| --- | --- | --- |
| `SLIPMAT_PASSWORD` | — | **Optional.** Setting it turns authentication on; unset means no login. |
| `SLIPMAT_SESSION_SECRET` | generated | Signs login sessions. Generated and stored on first run if unset. |
| `SLIPMAT_PORT` | `5544` | |
| `SLIPMAT_GUEST_PORT` | `5545` | The guest-only party port, for a tunnel to put on the internet. See [Guests outside your home](#guests-outside-your-home). |
| `SLIPMAT_PUBLIC_URL` | — | Where the guest port is reachable from outside, for invite links. Not needed with Tailscale Funnel, which is detected. |
| `SLIPMAT_SEED_IP` | — | Discovery fallback. |
| `SLIPMAT_STOREFRONT` | `us` | Apple Music country (`gb`, `us`, …) that party guests search. |
| `SLIPMAT_BONJOUR` | `1` | Advertises `_slipmat._tcp` over mDNS so the iOS app finds the server. `0` turns it off. |
| `SLIPMAT_HOMEKIT` | `0` | Set to `1` to enable the embedded HomeKit bridge. |
| `SLIPMAT_HOMEKIT_PIN` | generated | Pairing code. Generated on first run if unset, and shown in Settings. |
| `SLIPMAT_MQTT_URL` | — | Set to an `mqtt://` or `mqtts://` broker URL to publish to Home Assistant. |
| `PUID` / `PGID` | `10001` | User and group the server runs as. `/data` is handed to them on start. |

### Home Assistant

Slipmat can publish to an MQTT broker, such as Home Assistant's Mosquitto add-on, and announce
itself with MQTT discovery. A **Slipmat** device then appears under the MQTT integration, with no
YAML to write:

- A **switch for every preset**: on starts it, off stops it, and it shows whether it's playing.
- A **Pause All Music** button, which leaves TV audio alone as everywhere else.
- A **Mute All** switch that's on when every room is muted.
- A **mute switch for every room**. A room that's offline shows as unavailable rather than
  disappearing, so automations using it keep working.

Point it at the broker with a user made for it (in Home Assistant, a person under **Settings →
People** works with the Mosquitto add-on):

```sh
SLIPMAT_MQTT_URL=mqtt://homeassistant.local:1883
SLIPMAT_MQTT_USERNAME=slipmat
SLIPMAT_MQTT_PASSWORD=…
```

Credentials can also go in the URL. `SLIPMAT_MQTT_DISCOVERY_PREFIX` (default `homeassistant`) and
`SLIPMAT_MQTT_BASE_TOPIC` (default `slipmat`) change the topics; give each Slipmat its own base
topic if you run more than one. If the broker is down, Slipmat carries on and keeps trying in the
background. Settings shows whether it's connected.

A room you've removed from Sonos stays as an unavailable entity, since Slipmat can't tell it from
one that's unplugged. To tidy it away, clear its retained discovery message, for example with
`mosquitto_pub -r -n -t homeassistant/switch/slipmat/zone_<zone id>_mute/config`. Deleting the
Slipmat device in Home Assistant does the same for every entity, and Slipmat then republishes the
ones that are current.

### Authentication is optional

Slipmat runs without a login by default, and that's deliberate rather than an oversight: Sonos has
no authentication of its own, so anything already on your network can control the speakers. Putting
a password in front of Slipmat wouldn't change that.

Set `SLIPMAT_PASSWORD` to turn it on. Worth doing if you expose Slipmat beyond the LAN, or if not
everyone in the house should be able to edit presets.

Two protections apply either way:

- **Webhook URLs always carry a per-preset secret token** rather than relying on a session, so they
  work from Shortcuts, Node-RED and the like. Regenerate a token from the preset editor if one leaks.
- **A host-header allowlist** blocks DNS rebinding, which is the one thing a browser on your network
  can do to an open LAN service.

## Development

`SLIPMAT_FAKE_SONOS=1` runs against an invented household instead of real speakers. It's what the
screenshots above were taken from: `just readme-images` regenerates them.

Requires Node 24+, [pnpm](https://pnpm.io) and [just](https://github.com/casey/just).

```sh
just install
just dev        # API on :5544, UI on :5545 with a proxy to the API
just check      # lint, typecheck, test
```

> ⚠️ **Tests never touch real speakers.** They run against the fake Sonos layer. Anything that
> would mutate real hardware needs an explicit ask first — see [`CLAUDE.md`](CLAUDE.md).

`just release` tags a new version, offering the next major, minor or patch, and CI publishes it
as `latest` once the checks pass. Pushes to `main` publish `edge` only.

Personal recipes, such as a deploy to your own server, can go in a gitignored
`local/local.just`; the justfile imports it when it exists.

## Prior art

[`jishi/node-sonos-http-api`](https://github.com/jishi/node-sonos-http-api) pioneered this shape and
its preset semantics were a useful reference. Slipmat is built on
[`@svrooij/sonos`](https://github.com/svrooij/node-sonos-ts) instead — actively maintained, fully
typed, with the event subscriptions the preset state tracking needs.

## License

[MIT](LICENSE)
