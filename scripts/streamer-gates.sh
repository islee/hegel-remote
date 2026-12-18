#!/usr/bin/env bash
# streamer-gates.sh: static gates for the UPnP streamer code (G-RO: the read-only target and the CLI send no write
#   and, from WS3b, Core and the apps (which now read the renderer)).
#
# Purpose: HegelStreamer is linked by hegelctl, which is run against the real amplifier; nothing in either may be able to
#   send a UPnP write. The type-level guarantee is the closed internal `ReadAction` enum; this script checks it and
#   backs it with a denylist. Run by scripts/verify.sh; exit 0 only when every gate passes.
# Context: every grep's status is captured: 1 = no match (clean), 0 = match (violation), anything else = gate failure.
#   Each gate checks that its scan directories exist and hold Swift files, and runs a positive control in the real tree.
#   The denylist is a backstop, not a proof: a write name built by concatenation, an implicit enum raw value outside
#   ReadAction or a multi-line literal passes it (a runtime guard is issue #33).
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "streamer-gates: FAIL $*" >&2; exit 1; }
need_swift_dir() {
  [ -d "$1" ] || fail "missing directory $1"
  compgen -G "$1/*.swift" > /dev/null || fail "no .swift files in $1"
}
expect_no_match() {  # <what> <grep args...>
  local what=$1 rc=0; shift
  grep "$@" || rc=$?
  [ "$rc" -eq 1 ] || fail "$what (grep exit $rc)"
}
expect_match() {  # <what> <grep args...>
  local what=$1 rc=0; shift
  grep -q "$@" || rc=$?
  [ "$rc" -eq 0 ] || fail "positive control: $what (grep exit $rc)"
}

NAMES='(Play|Pause|Stop|Seek|Next|Previous|Record|SetAVTransportURI|SetNextAVTransportURI|SetPlayMode|SetRecordQualityMode|SetVolume|SetVolumeDB|SetMute|SetLoudness|SelectPreset|CreateObject|DestroyObject|UpdateObject|ImportResource|ExportResource|DeleteResource|StopTransferResource|CreateReference|PrepareForConnection|ConnectionComplete|X_[A-Za-z0-9_]+)'
# A write name as a whole literal ("SetVolume"), or inside one after '#', ':' or '<u:' ("...AVTransport:1#Play",
# "<u:SetVolume xmlns:u=...">), ending at a non-identifier character.
WRITES="\"$NAMES\"|\"[^\"]*[#:]$NAMES([^A-Za-z0-9_]|\")"

# --- G-RO -------------------------------------------------------------------------------------------------------
need_swift_dir Sources/HegelStreamer
need_swift_dir Sources/hegelctl
expect_match '"GetTransportInfo" in Sources/HegelStreamer' -rn --include='*.swift' '"GetTransportInfo"' Sources/HegelStreamer

# (a) ReadAction: every case line has an explicit raw value (an implicit one is the case name, which could be Play),
#     at least 3, every one Get* or Browse.
read_file=Sources/HegelStreamer/StreamerHTTP.swift
[ -f "$read_file" ] || fail "missing $read_file"
body=$(awk '/enum ReadAction/ { inside = 1; next } inside && /^[[:space:]]*}/ { exit } inside' "$read_file")
multi=$(printf '%s\n' "$body" | grep -E '^[[:space:]]*case[[:space:]].*,' || true)
[ -z "$multi" ] || fail "ReadAction declares several cases on one line (one case per line): $multi"
semi=$(printf '%s\n' "$body" | grep -n ';' || true)
[ -z "$semi" ] || fail "ReadAction body contains ';' (one case per line, no statement separators): $semi"
raws=$(printf '%s\n' "$body" \
  | grep -Eo 'case[[:space:]]+[A-Za-z0-9_]+[[:space:]]*=[[:space:]]*"[^"]*"' | grep -Eo '"[^"]*"' || true)
n=$(printf '%s\n' "$raws" | grep -c '"' || true)
ncase=$(printf '%s\n' "$body" | awk '/^[[:space:]]*case[[:space:]]/ { c++ } END { print c + 0 }')
[ "$ncase" -eq "$n" ] || fail "ReadAction has $ncase case lines but $n explicit raw values (every case must be written case x = \"Name\")"
[ "$n" -ge 3 ] || fail "ReadAction has $n explicit raw values (need >= 3, each written as case x = \"Name\")"
bad=$(printf '%s\n' "$raws" | grep -Ev '^"(Get[A-Za-z0-9]*|Browse)"$' || true)
[ -z "$bad" ] || fail "ReadAction raw values not Get*/Browse: $bad"

# (b) denylist backstop over the read-only target and the CLI.
expect_no_match 'write action name in HegelStreamer or hegelctl' -rnE --include='*.swift' "$WRITES" Sources/HegelStreamer Sources/hegelctl

# (c) the CLI calls reader methods only: no SOAP codec, raw HTTP or URLSession of its own.
expect_match 'perform( in Sources/HegelStreamer (control for the CLI pattern)' -rnE --include='*.swift' '\.perform\(' Sources/HegelStreamer
expect_no_match 'hegelctl composes SOAP or HTTP itself' -rnE --include='*.swift' 'SOAP\.|\.perform\(|URLSession|URLRequest' Sources/hegelctl

echo "streamer-gates: G-RO ok ($n read actions)"

# --- G-RO, app side (WS3b): every target the apps link, and the apps, send no UPnP write ----------------------
# The apps link HegelProtocol, HegelClient, HegelDiscovery, HegelStreamer (checked above) and HegelRemoteCore
# (project.yml); HegelFakeAmp and fakeamp are dev-only and hold the fake's write handlers.
APP_SIDE="Sources/HegelProtocol Sources/HegelClient Sources/HegelDiscovery Sources/HegelRemoteCore App"
for d in $APP_SIDE Sources/HegelRemoteCore/Playback App/Views; do need_swift_dir "$d"; done
expect_match 'write name in Sources/HegelFakeAmp (control for the app-side denylist)' -rnE --include='*.swift' "$WRITES" Sources/HegelFakeAmp
expect_match 'embedded write name control' -E "$WRITES" <<< 'x = "urn:schemas-upnp-org:service:AVTransport:1#SetVolume"'
expect_match 'element write name control' -E "$WRITES" <<< 'x = "<u:Play xmlns:u=\"urn\">"'
expect_no_match 'write action name in an app-linked target or App' -rnE --include='*.swift' "$WRITES" $APP_SIDE
expect_match 'SOAPACTION in Sources/HegelStreamer (control for the SOAP pattern)' -rniE --include='*.swift' 'soapaction' Sources/HegelStreamer
expect_no_match 'an app-linked target or App composes SOAP itself' -rniE --include='*.swift' 'SOAP\.|SOAPClient|soapaction' $APP_SIDE
echo "streamer-gates: G-RO app side ok (HegelProtocol, HegelClient, HegelDiscovery, HegelRemoteCore, App)"
