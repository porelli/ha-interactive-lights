# HA Interactive Lights

Make Home Assistant lights follow the music in the room or the picture on a TV. A small macOS
menu-bar app, **TV Lights**, runs on the Mac that drives the TV (or just sits near the speakers).
It has two modes:

- **Music:** listens to the Mac's microphone, finds the beat and the character of the sound, and sends
  each beat to Home Assistant with a strength and a colour.
- **Screen:** samples the screen at 64×36 up to 12 times a second and sends the colour of each edge
  zone (left, right, top, whole screen).

Home Assistant decides what the lights do with those events, so any light, or anything else HA can
control, can join in.

**Limits of screen mode:** DRM-protected video (Netflix, Apple TV+ and similar, in a browser or an
app) captures as black, so the lights dim for those. Plex, local files and games work. macOS also asks
periodically whether screen recording may continue.

## How it fits together

- **`input_select.tv_lights_mode`**: Off / On / Auto / Music / Screen. Off = the lights off, On =
  plain warm-white lights, Auto = follow the music or the TV depending on which player is playing,
  Music = always follow the music (any source: a record player, a guitar, a party), Screen = follow the TV. The
  app's menu and HA dashboards both switch it, so they always agree.
- **`binary_sensor.music_sync_active`**: the mode is Music, or the mode is Auto *and* a media player
  labelled **Music sync source** is playing (Echo speakers, a Spotify player, …).
- **`binary_sensor.screen_sync_active`**: the mode is Screen *and* the entity labelled **Screen sync
  TV** is on (always, if nothing has that label), or the mode is Auto *and* a media player labelled
  **Screen sync source** is playing (Plex, Kodi, …) or a Screen app is in front on the Mac while the TV
  is on. A Music app in front counts like a playing music player.
- **`input_text.tv_lights_front_app`**: the app in front on the Mac and its role, `<Role>: <name>`
  (`Screen: Kodi`, `None: Finder`, `None: display asleep`). The app creates it and keeps it current;
  that's how Kodi or Plex on the Mac can drive Auto mode without an HA media player.
- **`input_select.tv_lights_auto_priority`**: *Screen first* / *Music first*, for Auto when a music
  player and a screen player play at once.
- **`input_number.tv_lights_screen_off_delay`** / **`tv_lights_music_off_delay`**: how long screen or
  music sync must have stopped before the lights are restored (60 s and 3 s by default; some TVs report
  off for a few seconds while they're on).
- **`light.tv_lights`** (optional): a light group for plain on/off/dimming. Switching it off stops
  any sync; switching it on while the mode is Off sets the mode to On. Put it in another group (a
  "party mode", say) and that works too.
- **The app** subscribes to the two sensors over HA's WebSocket API. It opens the microphone only
  while music sync is active and captures the screen only while screen sync is active.
  - **Beats** (`music_sync_beat` events): bass-band onsets that rise above the room's noise floor
    (the quiet moments of the last 3 s), gated by a tempo estimate
    (autocorrelation of the onset envelope over the last 6 s, 70–180 BPM) so flashes land on the beat
    and off-beats are skipped unless they're accents. Each event has `strength` (0–1, relative to the
    song's strongest recent hits), `level` (dBFS), `hue` (0–360), `bpm` and `accent`. The hue is a
    colour family set by the spectral centroid (bass-heavy = red/orange, bright = blue/violet) that
    drifts a few degrees on each beat and jumps on accents.
  - **Screen** (`screen_sync_colors` events): `zones.<left|right|top|all>` =
    `{rgb, brightness, h, s, v}`, sent when a zone changes noticeably, plus a heartbeat every 10 s.
- **Automations** (`ha/automations.yaml`):
  - *TV lights sync start*: when a sync starts, snapshots every participating light into
    `scene.tv_lights_before`.
  - *TV lights sync stop*: when sync pauses while the mode is still Auto, Music or Screen (the
    players stopped, the TV went off) for the matching delay above, restores the snapshot.
  - *TV lights mode*: Off turns the lights off; On turns lights that are off or in an effect to
    2700 K, full brightness.
  - *TV lights manual control*: keeps the mode in step with `light.tv_lights`.
  - *Music sync beat*: colours the `music_sync` lights with the beat's hue, 25° apart, brightness
    from `strength`.
  - *Screen sync colours*: each zone colours the lights labelled `screen_sync_<zone>`.

### Which lights take part

Labels pick the lights, so adding one needs no automation changes:

- **Music sync**: the light flashes on the beat.
- **Screen sync left / right / top / all**: the light follows that part of the picture.

The app's Settings window sets these labels for you (Lights tab), and the **Music sync source**,
**Screen sync source** and **Screen sync TV** labels (Players & TV tab). For anything that isn't a light (a plug, a
fan), write an automation triggered by the `music_sync_beat` or `screen_sync_colors` event, with the
matching `_active` sensor as a condition.

### Tuya bulbs (tuya_local)

Many Tuya bulbs fade between colours in normal colour mode, which shows up as lag: brightness lands
on time and the colour arrives late. If a light's device has a `text.*_music` entity (the tuya_local
`rgbcw_lightbulb` profile has one, often disabled by default), the automations use the bulb's
music channel instead: *sync start* puts the light into its `Music` effect, and each update writes
`<mode><hue><sat><val>00000000`, where mode is `0` (jump, used for beats) or `1` (glide, used for the
screen), hue is 0–360 and sat/val are 0–1000, each as 4 hex digits. For example,
`000f003e801f400000000` is blue at full saturation, half brightness. Any other light gets a normal
`light.turn_on`.

## Home Assistant setup

Needs Home Assistant 2024.10 or later.

1. Create the helpers and the two sensors: copy `ha/package.yaml` into `/config/packages/` (with
   `homeassistant: packages: !include_dir_named packages` in `configuration.yaml`) and edit the
   lights of the `light.tv_lights` group, or make the same helpers in the UI. It also excludes the
   events and the two busy automations from the recorder. Restart HA.
2. Add the automations in `ha/automations.yaml` to `/config/automations.yaml` (or paste them one at
   a time into the automation editor's YAML mode) and reload automations.
3. Create a long-lived access token (your profile > Security) for the app. Labels and helpers are
   managed through the registry API, which needs an admin user.
4. In the app's Settings: **Lights** picks the lights (it creates the labels), **Players & TV** picks
   the TV, each player's and app's role and, on the first **Save**, creates the Auto priority and the
   two delay helpers.
5. Optional: a dashboard tile for `input_select.tv_lights_mode` with the *Select options* feature,
   and a light tile or button for `light.tv_lights`.

## The app

Menu bar: the status, the modes, **Settings…**, **Check for Updates…** and **Quit**. Icon:
lightbulb = off, filled lightbulb = on, house with a note = auto, note = music, TV = screen,
triangle = not connected. It's greyed out while a mode is waiting (nothing playing, TV off).

**Settings** (opens by itself until it's set up):

- **Connection:** Home Assistant instances found on the network (Bonjour), or a typed URL; the access
  token, with a button that opens HA's token page; **Test**; **Save and restart**.
- **Lights:** every HA light, with a *Music* switch and a *Screen position*. **Save** writes the
  labels in HA, so it takes effect at once.
- **Players & TV:** the TV that Screen mode waits for (any media player, remote, plug or TV switch, or
  none) and how long it may report off; for Auto, which sync wins when both kinds of player play and
  how long the music may pause; and each media player's role: *Music* (starts music sync in Auto),
  *Screen* (starts screen sync in Auto) or none; the same roles for **apps on this Mac** while
  they're in front (Kodi, Plex HTPC, VLC, IINA and Infuse default to Screen; **Add an app…** for one
  that isn't running, a Plex web app say). **Save** writes the labels and helpers in HA, creating the
  helpers if they're missing; the app roles are kept in `config.json`.
- **Permissions:** microphone and screen recording status, **Request**, **Open System Settings**.
- **Tuning:** a live microphone meter (level, the silence gate, a dot on each detected beat, tempo,
  beat clarity, input volume) and **Calibrate**: 5 s of the room as it usually is, then 12 s of music.
  It sets the Mac's input volume so music lands around -24 dBFS, puts the silence gate between the
  room noise and the music when they're far enough apart, and sets beat clarity and the lone-hit
  threshold above what the room's noise produced. Plus the knobs below, as sliders.
- **Updates:** version, automatic updates, **Check for Updates…**.

**Configuration** lives in `~/Library/Application Support/music-sync/config.json` (mode 600; it holds
the token). Music: `sensitivity` (higher = fewer beats), `min_interval` (seconds between beats),
`min_level_db` (silence gate), `beat_clarity` (0–1: how periodic the onsets must be before the
tempo locks and beats are sent; room noise sits around 0.1, music with drums 0.3+), `lone_hit_db`
(without a locked tempo, only hits this far above the bass noise floor count). Screen: `screen_fps`, `screen_min_change`, `screen_saturation`,
`screen_brightness_gain`, `screen_smoothing`. Entity and event names can be changed too (see
`helper/Config.swift`).

**Testing without HA:** from a Terminal in the same desktop session,
`"TV Lights.app/Contents/MacOS/music-sync" config.json --listen` prints each beat and `--watch`
prints the screen zone colours.

## Building, installing, updating

Needs Xcode (or the command-line tools) and an Apple Development or Developer ID signing identity.
macOS won't keep privacy grants for ad-hoc signed apps, and the grants are tied to the identity and
bundle id, so keep both stable.

1. `cp local.env.example local/local.env` (after `mkdir local`) and fill it in. `local/` is
   git-ignored.
2. Make a Sparkle key: run `./build.sh` once (it downloads Sparkle 2.9.5 into `vendor/`, checksum-pinned),
   then `vendor/Sparkle-2.9.5/bin/generate_keys --account <SPARKLE_KEY_ACCOUNT>`, and put the public
   key in `SU_PUBLIC_KEY`. Back up the private key (`generate_keys -x <file>`).
3. `./build.sh` → `dist/TV Lights.app`, signed inside-out (never `--deep`). The build number is
   `BUILD_BASE` + the commit count; a dirty tree gets a `-dev` version.
4. `./deploy.sh` installs it on `HELPER_HOST` over SSH as a LaunchAgent in `HELPER_USER`'s desktop
   session, and writes `config.json` with the token from `TOKEN_FILE` on first install. Or copy the
   app to `~/Applications` and open it: it installs its own LaunchAgent on first run.
5. `./release.sh` ships updates: it needs a committed tree, builds, zips, signs the archive and the
   appcast with EdDSA, and uploads both to HA's `www` folder (`HA_WWW`, served at `FEED_BASE_URL`).
   The app checks hourly and installs at once (a menu-bar app never quits, so Sparkle's
   install-on-quit is overridden), keeping its permissions.

The feed can travel over plain HTTP on a LAN because the app requires a signed feed
(`SURequireSignedFeed`) and verifies archives before extracting them.

Notes:

- The app must run as a bundle in a logged-in desktop session; macOS won't show privacy prompts for
  a bare launchd binary. A copy opened by hand (Finder, `open`, Sparkle's relaunch) starts the
  LaunchAgent and exits, so only one copy runs. **Quit** is a clean exit, and the agent restarts only
  after a crash.
- Microphone: allowed through the usual prompt (Settings > Permissions > Request). Screen Recording:
  allow *TV Lights* in System Settings > Privacy & Security > Screen & System Audio Recording. The
  app retries screen capture every 15 s until it's allowed. On Macs with a custom SIP configuration,
  macOS may never show the prompts, and the grants have to be made in System Settings.
- A Mac with its lid closed and an external display keeps working, microphone included.

## Writing another client

Home Assistant only sees events and the mode, so a client for another platform (a Linux port, say)
needs no HA changes. It should:

- connect to `/api/websocket` with a long-lived token, and subscribe to `input_select.tv_lights_mode`
  and the two `_active` sensors;
- while `binary_sensor.music_sync_active` is on, fire `music_sync_beat` events with `strength` (0–1)
  and, optionally, `hue` (0–360; random if missing), `level`, `bpm` and `accent`;
- while `binary_sensor.screen_sync_active` is on, fire `screen_sync_colors` with
  `zones: {left|right|top|all: {rgb: [r, g, b], brightness: 0-255, h: 0-360, s: 0-1000, v: 10-1000}}`
  (`h`/`s`/`v` drive Tuya music channels; `rgb`/`brightness` drive any other light);
- switch modes with `input_select.select_option`.

## Licence

MIT, see [LICENSE](LICENSE).
