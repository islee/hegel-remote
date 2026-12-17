# HegelKit sources

Protocol and networking core for hegel-remote (Hegel amplifier remote). Protocol facts: `Docs/protocol.md`.

| Target | Platform | Role |
|---|---|---|
| `HegelProtocol` | any (stdlib only; builds on Linux) | `Command` encode, `PacketFramer`/`AmpEvent` decode, `AmpState`, `AmpModel` table |
| `HegelClient` | Apple (Network.framework) | `actor AmpClient`: connect, state stream, keepalive, paced writes, auto-reconnect |
| `HegelDiscovery` | Apple | `_raop`/`_airplay` Bonjour browse, `HegelNameMatcher`, confirm on port 50001 |
| `hegelctl` | macOS | CLI: `--host <ip> status|on|off|toggle|vol|mute|input|watch`, `discover`, `upnp status`, `upnp browse` (read only) |
| `HegelStreamer` | Apple (Linux-intended, Foundation only) | UPnP/DIDL/AirPlay codecs, read-only renderer reader and media-server browse; no write action (gate: scripts/streamer-gates.sh) |
| `HegelFakeAmp` | Apple, dev only | `FakeAmp`: in-process H590 emulator (broadcasts, `-e.1`, back-to-back drop quirk); used by tests |
| `fakeamp` | macOS, dev only | `swift run fakeamp [--port 50001] [--advertise]`: FakeAmp as a process for app development |
| `HegelRemoteCore` | Apple (iOS 17 / macOS 14) | the apps' logic layer: `AmpController`, `SettingsStore`, `Skin`, `InputCatalog`, `AmpAction`, playback drivers, custom buttons. No SwiftUI. Tests: `Tests/HegelRemoteCoreTests` (also run in the simulator via `project.yml`) |

## Patterns
1. Incoming packets are a state stream (the amp broadcasts to all clients); never pair a reply to a request.
2. Model data is one table (`AmpModel.all`); a new model is one entry.
3. Apple-only targets are declared in `Package.swift` only on non-Linux hosts.
4. Nothing here imports SwiftUI: the apps (`App/`) depend on these products, never the reverse. `HegelRemoteCore`
   is where app logic goes; `App/` holds only views and App Intents (see `Docs/architecture.md`).

## Gotchas
- Writes must be spaced (>= 50 ms); the amp drops back-to-back packets. `AmpClient` does this.
- `connect()` on a refused port takes the full `connectTimeout` (Network.framework reports `.waiting`, not failure).
- `hegelctl --no-keepalive` avoids sending `-r.3`; use it for read-only checks.
- `fakeamp --advertise` publishes a bogus `_raop._tcp` "H590" that every AirPlay picker on the LAN will list; off by default.
- UPnP faults arrive as HTTP 500 with a SOAP body.
