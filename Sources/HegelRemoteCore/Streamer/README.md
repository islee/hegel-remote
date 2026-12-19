# Streamer (play guard and media library)

## Purpose
The only code in the apps' logic layer that writes to the amp's UPnP renderer, and the rule that every app-issued
Play goes through one safety sequence first. A Play on the amp's renderer may set the amp to a stale UPnP volume
(see `Docs/architecture.md`), so the guard syncs the renderer to the amp's freshly read IP volume before each Play and watches
the amp afterwards. Everything else in Core and HegelStreamer that touches a renderer is read-only; the reasoning and
the step list are in `Docs/architecture.md` ("Streamer play guard").

The media library (`MediaServers`, `LibraryBrowser`) is read-only: it sends only description GETs and `Browse` /
`GetProtocolInfo` reads through `EgressPolicy`, and it never calls the play guard or `RendererTransport`.

## Design
- One actor, `PlayGuard` (owned by `AmpController`, one per process), runs push, resume and advance; starts are
  serialised. The step-by-step sequence lives in `Docs/architecture.md` ("Streamer play guard"); in short, the
  baseline volume and mute read opens the watch window before any input switch, the ceiling is checked before and
  after a switch, and the renderer is synced to the amp before the URI and Play.
- Every start fetches the renderer's description afresh (one GET per start) and continues only when its `modelName`
  is one of the model row's `rendererModelNames`; otherwise `.rendererUnconfirmed`, with no input switch and no write.
  `friendlyName` is user-set and never used.
- The permit: `PlayPermit` is a `~Copyable` token with a `fileprivate init` in `PlayGuard.swift`. `RendererTransport`'s
  `setURI`, `play` and `setVolume` each take one `consuming`, so no other file compiles those writes and a permit
  cannot be spent twice. The guard mints one per write, just before it.
- Why one writer: the read senders run `EgressPolicy`, which refuses every write and is never loosened. Writes get a
  separate sender, `RendererTransport` (its own ephemeral session, no redirects, capped bodies, only the control URL
  on the description's host and port, envelopes from `SOAP.envelope`, which is `package`), so the static gate can
  allowlist one path and keep every other app-linked file write-free.
- `stop` takes an `OwnSession`, made only by `PushLedger`, and checks the renderer still holds that URI: the app
  stops only a stream it started. `pause` takes no token (pausing any session is allowed).
- The latch and the ceiling: after a volume or mute excursion in the watch window the guard restores the amp over
  IP, stops the own stream and sets a persisted latch; streamer playback stays off until the user clears it
  (`AmpController.clearStreamerPlayLatch`). The ceiling is the highest amp volume at which a start is allowed
  (`SettingsStore.maxStreamerPlayVolume`; its default is there). Both live in one JSON value under `streamerGuard`.

## Entry points
- `AmpController.startStreamerPlay(_:)`: builds the transport from the exact model row and calls
  `PlayGuard.start(_:target:)`.
- `PlayGuard.noteAppVolume(_:)`: `AmpController` awaits it before its own IP volume writes, so the guard does not
  restore the app's own change.
- `LibraryBrowser` (`addServer`, `page`, `LibraryPage.loadMore`) and `MediaServers.resolve`: the library.
- `PlayRefusal`: every reason a start was refused or latched, with the user-facing message.
- `scripts/streamer-gates.sh`: the static gate that allowlists `RendererTransport.swift` and checks the tokens.

## Gotchas
- Nothing in `App/` calls `startStreamerPlay` yet (it is internal; WS6a adds the first caller). Settings' "Streamer
  playback" section (#54) edits the ceiling, shows the latch reason with a confirmed re-enable, and holds the session
  switch only for an `.unmeasured` row (none ships since WS9); its conditions come from `SettingsStore.streamerPlayMode` (exact model row).
  Until then no app path sends a renderer write; the guard is tested against `FakeRenderer` only.
- The guard state is read from UserDefaults only when no overriding domain holds the `streamerGuard` key. A launch
  argument (`-streamerGuard ...`), the registration domain or the global domain makes it read as latched with the
  ceiling at the model's minimum, so no launch argument can raise the ceiling or clear the latch, and Settings refuses the ceiling edit and the clear
  in that state (`streamerPlaySettingsEditable`).
- The amp address (and so the model id and its source, which decide the streamer policy) is one stored value: a launch argument supplies all of it or none, and no domain pairs its id or source with another's (`SettingsStore.loadAmpAddress`, #68).
- Under `followsAtSet` the guard's pre-Play sync is an amp volume write whose value is a volume read earlier in the start, so a knob-down in that gap can be pushed back up (the guard then restores and latches); no app caller may ship until the sync sends a fresh lower value. `followsAtSet` does not mean Play is inert.
- `allowStreamerPlay` (experimental play on an unmeasured model) is session-only: never persisted, off at every launch.
- An unknown model id is `.unmeasured`, never the H590 fallback; policy comes only from an exact model-id row, and an assumed model id (manual entry without a pick, discovery without a name match, an install from before #51) gets no streamer policy until the user picks the model.
- Siri and Shortcuts intents hold no controller, so a volume change from an intent inside a watch window is read as
  an excursion: it is restored and latches (the safe direction).
- A radio station URL is the same for every control point, so another app playing the same station reads as own and
  a Stop is allowed on it (stated limit in `PushLedger`).
- `streamer-gates.sh`: a write name or SOAP composition outside `RendererTransport.swift` fails G-RO (app-linked
  sources, not tests); `PlayPermit(` outside `PlayGuard.swift`, `OwnSession(` outside `PushLedger.swift` and any
  extension of either type fail G-ID, tests included.
- Library: the amp-host rules differ from #43 on purpose. (a) a typed host equal to the amp's is refused; (b) a URL at
  the amp's host and IP control port is refused before any request; (c) the amp's host on another port is allowed
  through to the MediaServer check (the amp's renderer description is rejected as not a media server). Rule (b) is
  applied at add and before every page.
- Library: pages advance by `NumberReturned`; TotalMatches 0 with a full page means unknown, so paging continues until
  a short page. Nodes are identified by position, never by the server's object id.
- Library: `KnownServerPath.all` lists only verified paths (Plex). One `GetProtocolInfo` per amp and model for the
  browser's life; the model row's list is the fallback, retried by the first load of a server's root.
- Library: with no amp configured, a URL at the standard control port (50001) is refused too; a URL with a query is
  refused (a credential could ride in it). A cancelled load is a no-op, and a page that adds no node ends paging.
