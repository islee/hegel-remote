# H590 capability inventory: every input, every control channel, what each can read and do

The reference for "is this possible?" questions. Wire details for IP control live in `protocol.md`; app design in
`architecture.md`. Tags: **[A]** Hegel "IP Control Codes" sheet (2024-04-30), **[B]** H590 control sheet (2018),
**[L]** observed live on a real H590 (date given), **[R]** relayed from external research, not observed here.
Live reads were read-only (queries, `Get*` SOAP actions, HTTP GETs); `<amp>` is the amp's LAN address.

## 1. Audio inputs

Selected with IP control `-i.<n>` (or the front panel / RC8). Numbers per `AmpModel.h590` (inferred mapping, see
`protocol.md` "Inputs").

| # | Input | Kind |
|---|---|---|
| 1-2 | XLR 1, XLR 2 | analog, balanced |
| 3-5 | Analog 1-3 | analog, RCA |
| 6 | BNC | digital S/PDIF |
| 7 | Coaxial | digital S/PDIF |
| 8-10 | Optical 1-3 | digital TOSLINK |
| 11 | USB | digital, USB audio from a computer or streamer |
| 12 | Network | the built-in streamer: every network source in section 2 plays here [L 2026-11-16] |

A network stream to the amp is silent unless input 12 is selected, so whatever starts one must select it.

## 2. Network sources into input 12

| Source | How a sender finds it | Endpoint [L 2026-12-17] | Notes |
|---|---|---|---|
| AirPlay 2 | Bonjour `_airplay._tcp` "H590", `_raop._tcp` "<id>@H590" | TCP 7000 | The sender holds the queue and the controls |
| UPnP / DLNA renderer | SSDP (answered 2026-11-16 [L]; answered neither multicast nor unicast search on 2026-12-17 [L]) | HTTP 38400, `/description.xml` | DLNA DMR-1.50, MediaRenderer:1. The controller pushes a URL and the amp fetches it; description `manufacturer` Hegel, `modelName` H590 (checked at every app start, #67) [L 2026-12-17] |
| Spotify Connect | Bonjour `_spotify-connect._tcp` "H590" | HTTP 9095, `/zc/0` | Spotify app only; Web API control needs Premium [R] |
| Roon Ready | Roon's own discovery | not probed | Listed by Hegel [R]; no `_roon._tcp` record (Roon does not use Bonjour, so absence proves nothing) |
| TIDAL Connect, Qobuz Connect | n/a | n/a | Hegel lists them for H150/H400/H600, not the H590 [R 2026-12-17] |
| Chromecast | n/a | no `_googlecast._tcp` record [L 2026-12-17] | Not supported |

UPnP sink formats (`ConnectionManager#GetProtocolInfo`, [L 2026-12-17]): `audio/flac`, `audio/x-flac`, `audio/wav`,
`audio/x-wav`, `audio/L16` at 44.1 / 48 kHz (mono, stereo), `audio/mpeg`, `audio/mp4`, `audio/vnd.dlna.adts` (AAC),
`audio/3gpp`, `audio/x-ms-wma`, `application/ogg`. HLS is not listed. The highest FLAC/WAV sample rate is not declared.
The amp fetched an HTTPS Plex `plex.direct` file URL itself [L 2026-12-10].

A DLNA media server on the LAN [L 2026-12-17]: Plex Media Server's DLNA server (Platinum 1.0.5.13) describes itself at `http://<server>:32469/DeviceDescription.xml` with ContentDirectory:1, ConnectionManager:1 and X_MS_MediaReceiverRegistrar:1. Tree: `0` → Video, Music, Photos; Music → Music plus channel, shared, queue and recommendation folders; Music/Music → All Artists, By Album, By Genre, By Decade, By Year, By Collection, Recently Added, By Folder. A track's `res` carries duration, bitrate (bytes per second), sampleFrequency and nrAudioChannels, not bitsPerSample; on that server its URL was plain HTTP without a token and answered Range requests (other servers may put tokens in it). Read-only check: `hegelctl upnp browse --url <description url> [objectID]`.

## 3. Control channels and what each can do

### 3.1 IP control, TCP 50001 (what hegel-remote uses)
- Control: power on/off/toggle, input 1-12, volume 0-100 and step up/down, mute on/off/toggle, connection-reset timer
  [A]. Works with the amp in standby (`-p.1` wakes it) [L].
- Read: the same four states. Every change, from any source (front panel, RC8, other clients), is pushed to every
  connected client [L].
- No transport, no track info: every other command letter a-z returns `-e.2` [L 2026-11-16].

### 3.2 UPnP control, HTTP 38400 [L 2026-12-17]
- AVTransport: `SetAVTransportURI`, `Play`, `Pause`, `Stop`, `Seek`, `Next`, `Previous`, `SetPlayMode` (NORMAL,
  SHUFFLE, REPEAT_ONE, REPEAT_TRACK, REPEAT_ALL), `GetMediaInfo`, `GetTransportInfo`, `GetPositionInfo`,
  `GetDeviceCapabilities`, `GetTransportSettings`, `GetCurrentTransportActions`. **No `SetNextAVTransportURI`** (401 when sent [L 2026-12-19]): the amp
  holds one track, so the controller must start each next track itself, and gapless needs one continuous stream.
  The state variables include `NumberOfTracks`, `CurrentTrack` and `NextAVTransportURI`, and the play modes include
  `REPEAT_ALL`: what a renderer needs to play a multi-track URI (a playlist URL or a DIDL-Lite container) by itself,
  with `Next` / `Previous` moving within it [L 2026-12-17, state variable list]. The H590 does not accept one: for an M3U URL, and for a
  DIDL-Lite document of three `<item>`s (not a `<container>`) fetched by URL, `SetAVTransportURI` returned 200, the amp
  fetched the file once and `Play` returned 501 [L 2026-12-19]; `GetProtocolInfo` lists no playlist type. With a single-track URI, `Next` / `Previous` have nothing to act on.
- RenderingControl: `GetVolume`, `SetVolume` (0-100), `GetMute`, `SetMute`, `ListPresets`, `SelectPreset`.
- ConnectionManager: `GetProtocolInfo`, `GetCurrentConnectionIDs`, `GetCurrentConnectionInfo`.
- Eventing: each service has an `eventSub` URL (GENA). The controller must run an HTTP server to receive events.
- Read: transport state, current URI and its DIDL-Lite metadata (title, artist, album, art), position, duration.
  **Only for streams started over UPnP.** During an AirPlay session it reads exactly as idle (`NO_MEDIA_PRESENT`,
  empty URI) [L 2026-12-17].
- ⚠ UPnP volume is not the amp's volume: 38 over UPnP vs 25 over IP control [L 2026-12-17]; 50 vs 44
  [L 2026-12-07]. IP control is the only volume control hegel-remote uses. UPnP `SetVolume` is sent in one place
  only: the play guard's sync before an app-issued `Play` (`Sources/HegelRemoteCore/Streamer/PlayGuard.swift`), which
  sets the renderer to the amp's freshly read IP volume, reads it back, and watches the amp's IP volume afterwards.
  One downward `SetVolume` (15 to 12) moved the amp before the SOAP reply, on firmware p5123.32.1 [L 2026-12-19]; the
  H590 row is `followsAtSet`. Not measured: an upward `SetVolume`, Play with UPnP volume different from IP volume, the
  delay of a Play-time move, unmute by `SetVolume`, commands in standby, any other firmware (`Docs/protocol.md`). The
  app never sends `SetMute`, `Seek`, `Next`, `Previous` or
  `SetPlayMode`, and `Stop` only on a stream it started.
- Answers while the amp is in standby [L 2026-11-16]. Starting a stream does not select input 12 or power on by itself
  (send those over IP control first).

### 3.3 AirPlay info, HTTP 7000 `/info` (read only)
- Name, model, `sourceVersion` 366.0, `statusFlags` [L 2026-12-17]. **Bit 0x800 was set while an AirPlay session
  played (0x804) and clear after it stopped (0x4)** [L 2026-12-17, one on/off pair]; it means an AirPlay session is
  connected, set while paused too [L 2026-12-19]. The unofficial spec names that
  bit "DeviceSupportsRelay" [R], so treat it as an observed hint that a firmware update could change. The Bonjour
  `_raop` record's `sf=` field carries the same value.
- No track info, no sender identity.

### 3.4 Spotify Connect, HTTP 9095 `/zc/0?action=getInfo` (read only)
- Device name, brand, model, library version, and `activeUser` (empty when no Spotify session) [L 2026-12-17].
  Whether `activeUser` is set during playback is not tested. No track info at this endpoint.

### 3.5 Web configuration, HTTP 80 (no auth)
- Device name (`/goform/HandleDeviceName`), network settings (`/goform/ProfileSettingHandler`), firmware update
  (`/goform/UpgradeDevice`) [L 2026-11-16]. No playback state (`/index.asp`, `/status.asp`) [L 2026-12-17].

### 3.6 Front panel and RC8 infrared remote
- Everything in 3.1, plus the settings IP control cannot reach: DAC-Loop on/off, max volume, startup volume, sleep
  timer, home-theatre mode (see `architecture.md`, last sections).

## 4. What hegel-remote can show and control, per source

"Title" = track or station title in the app. "Transport" = Prev / Play-Pause / Next from the app. The app always
has power, input, volume and mute over IP control.

| What is playing | Title | Transport | Why |
|---|---|---|---|
| AirPlay from an iPhone or Mac app | no | no | No amp-side metadata (3.2, 3.3); iOS has no API to read or drive another app's Now Playing [R]. "AirPlay in use" is detectable (3.3) |
| AirPlay from Apple's Music app on the same iPhone | possible | possible | `MPMusicPlayerController.systemMusicPlayer` covers the Music app only [R]; not built |
| Spotify Connect | no | no | Needs the Spotify Web API (Premium) |
| A stream started over UPnP by another controller (mConnect, BubbleUPnP, Music Assistant, a Plex bridge) | yes | Play/Pause/Stop/Seek | From AVTransport (3.2). Next/Prev belong to that controller's queue |
| A stream started over UPnP by hegel-remote (radio, NAS files) | yes | yes | The app holds the queue; on iOS it advances only while the app runs [R] |
| Plexamp headless or desktop feeding any input (`PlexampDriver`) | yes | yes | Plex Companion player API on port 32500 (built; the command endpoints are tested against a fake only) |
| Any player on a USB / digital / analog input | no | Mac only | Mac media keys (built) drive the Mac's Now Playing app; no state |

## 5. Not possible over the network
- Transport or track info over IP control (3.1).
- Track info for AirPlay or Spotify Connect from the amp (3.2-3.4).
- Queuing the next track on the amp (no `SetNextAVTransportURI`), or handing it an amp-held playlist (501).
- DAC-Loop, max/startup volume, sleep timer, home-theatre mode (3.6).
- Chromecast, TIDAL Connect, Qobuz Connect (section 2).

## 6. Open (cheap probes, not yet run)
- Does the amp play an HLS URL or a `.pls` link? (Answered: no ICY title via `GetPositionInfo` / `GetMediaInfo`, only the
  pushed DIDL title [L 2026-12-19].)
- Highest FLAC sample rate accepted over UPnP.
- Is `activeUser` (3.4) set during a Spotify session; is bit 0x800 (3.3) set from a Mac sender?
- Is Roon Ready reachable from a Roon core on this LAN?
