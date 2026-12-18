# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

SwiftUI remote (iOS 17+ / macOS 14+) for Hegel amplifiers over IP control (TCP 50001), plus Siri / Shortcuts.
Public repository: nothing private goes in it. Unofficial: never use Hegel artwork, logos, wordmark or typeface.

Read first: `README.md` (build, signing, fakeamp), `Docs/architecture.md` (layers, data tables, what the amp cannot
do), `Docs/protocol.md` (wire protocol and live findings), `Docs/capabilities.md` (every input and control channel,
what each can read and do), `Sources/README.md` (package targets, gotchas).

## Commands

```sh
bash scripts/verify.sh                        # the full check before a merge: warning-free builds, tests + count floor, both apps, iOS test bundle; ~5 min
swift test                                   # all package tests (HegelKit + HegelRemoteCore), swift-testing
swift test --filter WheelDetentTests         # one suite or test (regex over names)
swift run fakeamp                            # H590 emulator on 127.0.0.1:50001 for running the apps
swift run fakeamp --renderer                 # + a UPnP renderer on 127.0.0.1:38400 (FakeRenderer; /info on the same port)
swift run hegelctl --host <ip> --no-keepalive status   # a read-only check against a real amp (TCP 50001)
swift run hegelctl upnp status --host <ip>   # a second read-only check: the renderer's UPnP and AirPlay state (HTTP GET and read-only SOAP)
swift run hegelctl upnp browse --url <description url> [objectID]   # one page of a DLNA media server (read-only Browse)
bash scripts/streamer-gates.sh                # static gates: G-RO (HegelStreamer, hegelctl and the app side send no UPnP write, except Core's RendererTransport) and G-ID (a network-API tripwire); verify.sh runs it
                                              # Core's only renderer writer is RendererTransport; its Play, SetURI and SetVolume need a PlayPermit from PlayGuard (Sources/HegelRemoteCore/Streamer/README.md)

xcodegen generate                            # project.yml -> HegelRemote.xcodeproj (generated, not tracked)
xcodebuild -scheme HegelRemote    -destination 'generic/platform=iOS Simulator' build CODE_SIGNING_ALLOWED=NO
xcodebuild -scheme HegelRemoteMac -destination 'platform=macOS'                 build CODE_SIGNING_ALLOWED=NO
xcodebuild test -scheme HegelRemoteMac -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO

python3 -I scripts/make_icon.py              # regenerate every icon under App/Assets.xcassets (Pillow); commit output
```

No linter is configured. The compiler is the check: Swift 6 language mode with complete strict concurrency, and the
Xcode targets treat warnings as errors (`project.yml`), so an `xcodebuild` build must stay warning-free.

Testing rules:
- A PR that adds tests raises `scripts/test-floor` in the same diff.
- Never point a test or a development run at the real amplifier. Tests start their own `FakeAmp` (and
  `FakeHTTPServer` for HTTP drivers, `FakeRenderer` for UPnP) on loopback.
- The Core tests run three ways from the same files: `swift test`, the non-hosted `HegelRemoteMacTests` bundle and
  the non-hosted iOS `HegelRemoteTests` bundle. The iOS simulator test runner hangs under Xcode 26.6 on the
  development Mac (any project); use `swift test` or the Mac destination.
- `fakeamp --advertise` publishes a bogus AirPlay "H590" to the whole LAN; leave it off unless testing discovery.

## Architecture

Two layers in one repo:
- **Swift package `HegelKit`** (`Package.swift`, `Sources/`, `Tests/`): `HegelProtocol` (stdlib/Foundation only,
  must keep building on Linux for a future web app), `HegelClient` (`actor AmpClient`, Network.framework),
  `HegelDiscovery`, `HegelStreamer` (read-only UPnP/DIDL/AirPlay renderer client, used by `hegelctl upnp status` and `upnp browse`),
  `hegelctl`, dev-only `HegelFakeAmp` / `fakeamp`, and `HegelRemoteCore`, the apps' logic layer.
  Apple-only targets are declared only on non-Linux hosts.
- **SwiftUI apps** (`App/`, built from `project.yml`): one source tree for both targets, platform differences as
  `#if os(...)`. `Views/` and `Intents/` are thin over Core.

Rules that span files:
- **Views never touch the network and never branch on an amp model.** All logic goes in `HegelRemoteCore`
  (no SwiftUI import there) so it is testable under `swift test`. Views read `AmpController` / `SettingsStore`.
- **Incoming packets are a state stream, not replies.** The amp broadcasts every change to every client; never pair
  a reply with a request. Commands go through `AmpAction`, shared by the UI, App Intents and custom buttons, and are
  confirmed by the next broadcast of that kind.
- **Writes are paced** (the amp drops back-to-back packets); `AmpClient` does it, and `AmpController` coalesces
  volume changes into one pending target.
- **Variations are data**: amp models (`AmpModel.all` + `ModelCapabilities.all`), skins (`Skin`, Codable JSON),
  inputs, playback targets (`PlaybackTarget` case + one `PlaybackDriver`), custom buttons. A new one is a row or a
  driver, not a new code path. The table of where each goes is in `Docs/architecture.md` ("Data, not code").
- Adding a model icon touches three places (`scripts/make_icon.py`, `AppIcons.availableModelIcons`,
  `ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES` in `project.yml`); see README "Icons".
- App Intents run in the app process with short `AmpSession`s; persistence is plain UserDefaults. Nothing may need a
  paid Apple capability (no App Groups, iCloud, push, SiriKit entitlement): the app must sign with a free account.
- The Hegel protocol has no transport commands and no DAC-Loop, sleep or max-volume control over IP; do not add
  amp actions for them (`Docs/architecture.md`, last sections).

## Conventions

- Every source file under `Sources/` and `App/` opens with a header comment (purpose, context, dependencies); see
  `AmpController.swift`. Test files have none.
- New protocol facts go in `Docs/protocol.md` tagged by source (`[A]` Hegel sheet, `[L]` observed live).
- When a change alters layering, a data table or a test count, update `Docs/architecture.md` / `README.md` with it.
