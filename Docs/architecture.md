# hegel-remote architecture

One repository, two layers:

```
Sources/HegelRemoteCore/   the apps' logic layer, a SwiftPM library, no SwiftUI: AmpController, SettingsStore, Skin,
                           InputCatalog, AmpActions, CustomButton, Playback/ (driver protocol + drivers),
                           Streamer/ (play guard; LibraryBrowser, the read-only media library), ModelCapabilities, WheelDetentTracker, ReadoutText, FontRegistry
Tests/HegelRemoteCoreTests/ its unit tests (`swift test` on macOS; the same files as a non-hosted simulator bundle)
Sources/, Tests/ (rest)    HegelKit: protocol, client, discovery, streamer (read-only UPnP/AirPlay), hegelctl, FakeAmp +
                           fakeamp (see Sources/README.md)
App/                       SwiftUI apps (iOS 17+, macOS 14+), one source tree, #if os(...) for the platform bits
  Intents/                 App Intents (Siri / Shortcuts) + App Shortcuts phrases, thin over Core
  Views/                   the screens, thin over Core
  Resources/Fonts/         Doto variable TTF (SIL OFL 1.1) + licence
Docs/                      protocol.md (wire protocol, live findings), this file, design/ (canvas), screenshots/
project.yml                XcodeGen spec -> HegelRemote.xcodeproj (generated, not tracked)
```

## Layers and the one rule

**Views never talk to the network and never branch on a model.** They read observable state from `AmpController`
and `SettingsStore` and call methods. Everything that could be reused by a widget, a Watch app or a web front end
sits in the `HegelRemoteCore` package target and imports only Foundation, Observation and HegelKit.

```
SwiftUI views / App Intents / (later: widgets, Watch)
        |            |
        v            v
  AmpController   AmpSession.run + AmpActionRunner        <- Core
        |            |
        v            v
     AmpClient (HegelKit: one TCP connection, paced writes, auto-reconnect, event stream)
        |
     the amp (TCP 50001) -- broadcasts every state change to all clients
```

### AmpController (`Sources/HegelRemoteCore/AmpController.swift`)
`@MainActor @Observable`. Owns the live `AmpClient`, folds its event stream into `amp: AmpState` and
`phase: idle | connecting | connected | unreachable(reason)`. Commands go through `AmpAction` so the UI, Siri and
custom buttons share one mapping to protocol packets and one confirmation rule (the next broadcast of that kind).

Volume is coalesced: wheel detents and slider drags set `pendingVolume`; one flush task sends `-v.<target>`
whenever the target changes (HegelKit paces writes at 100 ms because the H590 drops back-to-back packets) and
clears the pending value once the amp's reply catches up. The readout shows `displayVolume = pending ?? amp.volume`,
so it follows the finger; the amp's reply is always the truth (it may round when a max-volume limit is set).

Lifecycle: iOS drops the connection on background and reopens on foreground (a suspended socket is not
trustworthy); macOS keeps it. `AmpClient` reconnects with backoff on its own; the controller only maps its
connection events to `phase`.

### SettingsStore (`Sources/HegelRemoteCore/SettingsStore.swift`)
All persistence, UserDefaults-backed (free-account signing: no App Groups needed because intents run in the app
process). Scalars under plain keys (so `-lightSkinID silver` launch arguments override them, which the screenshot
script uses); collections as JSON. Holds: `AmpAddress` as one dictionary value `ampAddress` (host, port, model id, model source: detected / chosen / assumed, and name; an absent or unknown source reads as assumed). Only a launch argument may override it, and then whole
(`-ampAddress '{host=127.0.0.1;port=50001;modelID=h590;modelSource=userChosen;}'`, an old-style plist: the
argument parser drops JSON); any other overriding domain naming it, or any pre-#68 scalar address key in an
overriding domain, leaves the app with no amp for that run, and while overridden address edits are session-only.
The scalar keys of earlier builds are migrated once (no source: assumed) and removed. Also holds: `appearance`, the skin
pairing (`lightSkinID`, `darkSkinID`), `iconChoice`, `iconFollowsModel`, `volumeControlOverride`,
`[InputSetting]`, `[CustomButton]`, `[Skin]` user skins, the Plex client id, and the streamer play guard's state
(`maxStreamerPlayVolume`, default 70; `streamerPlayLatch`; `lastOwnStreamURI`) as one JSON value, so no launch
argument can raise the ceiling or clear the latch: the value is ignored when a launch argument (or the registration
or global domain) holds the key, and that case or an unreadable value reads as latched with the ceiling at the model's
minimum. The experimental
`allowStreamerPlay` switch is not stored: it lives in `AmpController` memory and is off at every launch.
Settings edits the ceiling within the model's volume range and clears the latch only by a confirmed tap, both refused
while an overriding domain holds the value; which controls show comes from `streamerPlayMode` (exact model row).

### Appearance, skin pairing, icon choice
(`Appearance.swift`, `IconChoice.swift`, pure Core logic with tests.)
- `AppearanceSetting` is `system` (default) / `light` / `dark`. `SkinPairing` names a light skin and a dark skin by
  id (default Silver / Black; any skin in either slot). `SkinResolver.resolve(appearance:systemIsDark:pairing:skins:)`
  returns the skin; a missing id falls back to Silver (light) or Black (dark).
- `SettingsStore.skin` is that resolver applied to `appearance`, `systemIsDark` (not persisted) and the pairing.
  The app side (`Views/ThemeSync.swift`, `followsTheme()`) sets `preferredColorScheme` from the appearance setting
  (nil for System) and writes the SwiftUI `colorScheme` into `systemIsDark`. An explicit Light/Dark ignores
  `systemIsDark`. Migration: the old single `skinID` key goes into the slot matching its darkness (the other keeps its
  default) on first read, then is removed; a light == dark pair left by build f7c36c7 is repaired once.
- `IconChoice` is `.default` or `.model(id)`; `AppIcons.availableModelIcons` lists models whose artwork exists
  (an unavailable stored choice resolves to the default) and while `iconFollowsModel` is on (the default) the
  effective icon is the selected model's (`AppIcons.icon(forModelID:)`, default icon for a model without artwork);
  picking an icon by hand turns following off. `App/AppIconApplier.swift` applies it: iOS calls
  `setAlternateIconName` only when the name differs and keeps a failure for Settings; macOS sets
  `NSApp.applicationIconImage` from `DockIcon-<Default|MODEL>-<Light|Dark>` and re-applies on KVO of
  `NSApp.effectiveAppearance` and on choice/appearance changes. The Finder and Dock show the default icon when the
  Mac app is not running. Icon art: `scripts/make_icon.py` (see README "Icons", including how to add a model).

### Data, not code
Per the project rule "one small interface, variations as data":

| Variation | Data type | Where a new one goes |
|---|---|---|
| Amp model | `AmpModel` (HegelKit: names, aliases, inputs) + `ModelCapabilities` (app: controls, volume range, support level, notes, `StreamerSpec`) | one row in each table |
| Amp streamer | `StreamerSpec` in `ModelCapabilities.all` (input, ports, `playVolume: UPnPVolumeBehaviour`, `sinkProtocolInfo`: the library's fallback sink) | one field on the model's row; `playVolume` is read only on an exact model-id match |
| Skin | `Skin` (Codable: colours, readout font, volume control) | a JSON file / pasted JSON; built-ins are the same type |
| Model icon | `MODELS` in `make_icon.py`, `AppIcons.availableModelIcons`, `ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES` | one entry in each (README "Icons") |
| Input | `InputSetting` (rename, enable, playback choice: automatic, none or a target) merged by `InputCatalog` | settings UI |
| Playback target | `PlaybackTarget` enum case + one `PlaybackDriver` | one case + one driver, `PlaybackDrivers.make` |
| Media server | `SavedMediaServer` (`SettingsStore.mediaServers`) + `KnownServerPath.all` (host-probe paths, verified only) | one saved entry from the Library view, or one `KnownServerPath` row |
| Custom button | `CustomButton { label, [ButtonAction] }`, `ButtonAction = amp(AmpAction) | http(HTTPRequestSpec)` | settings editor |

Only the H590 is `verified`; the other models are listed as `untested` in the picker (same five IP commands per
Hegel's sheet, never tried on a unit). Adding real support for one is a change to `ModelCapabilities.all`.

### Playback (`Sources/HegelRemoteCore/Playback/`)
The Hegel IP protocol has **no transport commands**: every letter a-z was probed with `-<x>.?` on the real amp
(2026-11-16); only `p i v m r` answer, everything else returns `-e.2`. So Prev / Play-Pause / Next go to whatever
feeds the current input, via a per-input `PlaybackTarget` and a driver per kind:

- `PlexampDriver`: Plex Companion player API, `GET http://<host>:32500/player/playback/{playPause|skipNext|skipPrevious}?type=music&commandID=n`,
  state from `/player/timeline/poll?wait=0&type=music&commandID=n`. The timeline endpoint was verified read-only
  against the owner's Plexamp headless; the command endpoints and the `X-Plex-*` headers are unverified on the
  real player (tested against a fake HTTP server only).
- `MacMediaKeysDriver` (macOS only): posts system media-key events; drives whatever owns Now Playing. No state.
- `StreamerDriver` (`.ampStreamer`): read-only observer of a UPnP renderer: the amp's own by default (Automatic), or
  any renderer the user gives by its description URL. It reads through HegelStreamer's
  `RendererReader` and `AirPlayInfo.fetch`, which can send no write; it exposes no commands and `send` throws. Poll
  precedence: active UPnP (playing, transitioning, paused), then the AirPlay hint (`/info` status bit 0x800), then a
  stopped UPnP item, then idle. UPnP comes first because the bit has been seen set while the transport read
  `NO_MEDIA_PRESENT`, and if it can be set while UPnP plays, hint-first would hide every UPnP card; during AirPlay the
  transport reads `NO_MEDIA_PRESENT`, so UPnP-first loses nothing. It polls every 5 s while the app is connected,
  stops when the app disconnects (iOS background) and resumes on reconnect (`.ready` restarts a stopped poll loop); the
  last state is dropped on disconnect, so no stale card shows.
- `UnavailablePlaybackDriver`: the "none" case; carries the one-line reason the UI shows.

- The choice is data (`PlaybackChoice`: `.automatic`, `.noTarget`, `.target`). `.automatic` resolves in `AmpController`
  (`playbackTarget`) through `ModelCapabilities.streamer`: on the model's streamer input (H590: input 12, UPnP port
  38400, AirPlay `/info` port 7000) it is the amp-streamer target for the amp's host, else no target. A loopback host
  gets no `/info` URL, because port 7000 there is this Mac's own AirPlay receiver (S6).
- The card's text comes from `NowPlayingLines` (views only lay it out); `AmpController.playback(_:)` refuses a command
  outside `playbackCommands`.
- Each driver declares `commands`, and `PlaybackDrivers.rowCommands` (exposed as `AmpController.playbackCommands`) is
  the one rule for which buttons a row shows (owner rule P14: a command path, and a reported state where the source has
  one; Mac media keys are the stateless case).
- Input settings are stored with the legacy `playbackTarget` key for Plexamp and media-keys targets only, so builds
  before the choice keep reading the list; `SettingsStore` decodes the list per element.
- Core's HTTP client (`HTTPClient`, refining HegelStreamer's `StreamerHTTP`) refuses redirects and caps bodies at
  1 MiB, custom-button HTTP actions included: a URL that redirects fails with its 3xx status ("The device answered
  HTTP 30x."). Both senders also run `EgressPolicy.check` (HegelStreamer) before any byte leaves: it refuses a non-token
  method, a request whose SOAPACTION header is not a read action with a byte-canonical envelope body, and a header-less
  request whose body contains `soapaction` (or that has a body stream).

- Custom buttons whose HTTP action targets the configured amp's host (any port) are refused before any action runs
  (WG-0): the amp's renderer and its web page share that host. Another name or address for the same device is not
  detected (owner-accepted residual).

### Library (`Sources/HegelRemoteCore/Streamer/MediaServers.swift`, `LibraryBrowser.swift`)
Read-only DLNA browse; it never reaches the play guard or the renderer writer. `LibraryBrowser` loads one Browse per
page, only on demand (a container is never scanned ahead; at most 5000 nodes per container), and pages advance by
the server's NumberReturned. Each track's `res` is chosen by `ResourcePicker`: streamable `http-get` only, then
those the amp's sink accepts, originals before transcodes, lossless before lossy; a track with none is greyed with the
reason. The sink is the amp's own `GetProtocolInfo` (model row's streamer, exact model match), read once per amp and
model, with the row's `sinkProtocolInfo` as fallback. A typed server is refused when it is the amp's host at the amp's
IP control port (before any request, at add and at every page).

### Streamer play guard (`Sources/HegelRemoteCore/Streamer/`)
The directory's own README holds the permit, the single writer, the latch and the gotchas; this section holds the
sequence.
A Play on the amp's own renderer may set the amp to a stale UPnP volume (38 vs 25 observed), so every app-issued Play
(push, resume, advance) runs one sequence in one actor, `PlayGuard` (owned by `AmpController`, one per process):

1. Refused before any write: latched, model `.unsafe`, model `.unmeasured` without the session switch (no shipped row after WS9; the H590 is `followsAtSet`), or no streamer
   input. Policy comes only from an exact model-id row of a detected or chosen model (an unknown id is `.unmeasured`, never the H590 fallback; an assumed one is refused `.modelAssumed` before the guard).
2. Its own short IP session (`AmpSession`, never the controller's socket); no reply within `freshRead`: refused.
3. `-p.?`; in standby: `-p.1`, read back, refused `.ampStarting` (press Play again). From standby the guard powers the amp on before the renderer identity check below, so a different Hegel at the stored address is powered on and then refused. `.advance` never powers on or
   switches input: it is refused unless the amp is on and on the streamer input. Then the renderer's description is
   fetched afresh and its `modelName` must be one of the model row's `rendererModelNames` (the H590 reports `H590`);
   otherwise, or with no answer, refused `.rendererUnconfirmed` before any input switch or renderer write; the writes
   of that start use that description.
4. Baseline `-v.?` / `-m.?`, read before the input switch; the watch window opens here.
5. `-i.?`, `-i.<n>` only when it differs, then read again (a rise is an excursion). Above the user ceiling: refused.
6. UPnP `SetVolume(v)`, `GetVolume` must equal v.
7. Push or advance: `PushLedger` records the URI as own, then `SetAVTransportURI`.
8. IP re-read: lower (knob down) runs 6 once more with the minimum and must then hold, else refused.
9. `Play`; poll the transport until `PLAYING` or `playingCap`; watch `postPlayingWatch` more.

During the window any `-v` above the accepted value (downward moves and `noteAppVolume` raise or lower it) or an
unmute is an excursion: restored over IP at once (once in the window), the own stream stopped (a foreign stream the
app resumed is paused), the latch persisted. A refusal after step 7 stops the own stream, and after every own stop
the window stays open `postStopWatch` with one more restore allowed, never a loop. Every exit after the window
opens goes through that same end (restores settled, own stream stopped, latch), and a start runs in a task of its own,
so a caller cancelled mid-sequence cannot cut the Stop, a restore or the latch. `AmpController` awaits
`noteAppVolume` before each of its own IP volume writes (setter, volume actions, custom buttons); App Intents hold no
controller, so a Siri volume change inside a window is restored and latches (the safe direction).

The token: `RendererTransport` (its own ephemeral `URLSession`, no redirects, bodies capped; envelopes from
`SOAP.envelope`, which is `package` so the apps and hegelctl cannot call it) sends only `WriteAction` (SetAVTransportURI,
Play, Pause, Stop, SetVolume). `setURI`, `play` and `setVolume` take a `consuming PlayPermit`: a `~Copyable` struct
with a private stored property and a `fileprivate init` in `PlayGuard.swift`, so no other file can make one and one
permit cannot be spent twice. `stop` takes an `OwnSession` (made only in `PushLedger.swift`) and also checks the
renderer still holds that URI. The read senders keep refusing every write (`EgressPolicy`); `scripts/streamer-gates.sh`
G-ID rows allow the session, header and envelope identifiers in `RendererTransport.swift` and forbid constructing or
extending either token anywhere else, tests included.

`QueueHost` (named, not built): whoever advances an album queue: the app (`LocalQueue`, WS7), later an amp-held
playlist or an AirPlay output; no protocol until a second host exists.

### Siri / Shortcuts (`App/Intents/`)
App Intents (no SiriKit entitlement). Each intent calls `IntentSupport.perform(AmpAction)`, which opens a short
`AmpSession` (connect, no keepalive, no auto-reconnect), sends, waits for the amp's confirming broadcast, and
returns the sentence Siri speaks ("Volume is 41."). They work with the UI closed because App Intents launch the
app in the background. `AmpInputEntity` exposes the enabled inputs under the user's names, so "switch the amp to
Pontus" resolves to input 1. An `Int` parameter cannot appear in an App Shortcut phrase, so "set the amp volume"
asks for the number.

### Fonts
Doto (SIL OFL 1.1, licence file beside it) is registered at launch with `CTFontManagerRegisterFontsForURL` on
both platforms, so there are no `UIAppFonts` / `ATSApplicationFontsPath` keys to keep in sync. If the family is
unavailable the readout uses the system monospaced font.

## Testing
- `swift test`: HegelKit (incl. the `FakeAmp` emulator with the back-to-back-drop quirk) plus
  `HegelRemoteCoreTests`: controller, intent path and custom buttons against `FakeAmp` on loopback
  (real sockets, real pacing); the play guard against `FakeAmp` + a strict `FakeRenderer` sharing one `EventLog`
  (`PlayGuardTests`); Plexamp driver and HTTP actions against `FakeHTTPServer`; skins, catalog, wheel
  math, readout and settings are pure. Minimum counts: `scripts/test-floor`, enforced by
  `scripts/verify.sh`.
- `xcodebuild test -scheme HegelRemoteMac -destination 'platform=macOS'` and
  `xcodebuild test -scheme HegelRemote -destination 'platform=iOS Simulator,...'` run the same Core tests as
  **non-hosted** bundles (no app launch involved). On the development Mac the simulator's xctest runner hangs
  before connecting under Xcode 26.6 for every project, hello-world included; the Mac destination works. Keeping
  the logic in a package target is what makes the tests independent of that.
- Interactive: `swift run fakeamp` is an H590 on 127.0.0.1:50001; the simulator shares the Mac's loopback.
  The real amp is never driven by tests or by development runs.

## What the amp cannot do over the network (so the app does not pretend)
- **DAC-Loop on/off**: set only in the device menu with the RC8 remote; the a-z probe found no IP command. Not
  offered as an amp action. A custom button's HTTP action can reach an IR blaster or a Home Assistant webhook
  later; the `ButtonAction` enum is open for an IR action kind.
- Sleep timer, home-theatre mode, startup volume, max volume: not reachable over IP either.
- **Future "amp settings" feature**: the H590 serves a web configuration page on port 80 (`/index.asp`, no
  auth) with forms for the device name (`/goform/HandleDeviceName`), network settings
  (`/goform/ProfileSettingHandler`) and firmware update (`/goform/UpgradeDevice`). Nothing in the app uses it yet;
  a settings screen could drive those three endpoints. Everything else stays front-panel only.

## Later stages (not blocked by this layout)
- Docker web app on Linux: reuse `HegelProtocol` (builds on Linux) and port `AmpClient` to a POSIX socket.
- Widgets / Watch: `AmpController` and `SettingsStore` have no SwiftUI dependency; a widget would need App Groups
  (paid account) to share UserDefaults, or its own `AmpSession` calls.
- Skin files: `Skin.decode(json:)` is the whole contract; `SettingsStore.userSkins` already stores decoded skins.
