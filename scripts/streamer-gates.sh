#!/usr/bin/env bash
# streamer-gates.sh: static gates for the UPnP streamer code (G-RO: the read-only target, the CLI, every target the
#   apps link and the apps send no UPnP write).
#
# Purpose: HegelStreamer is linked by hegelctl, which is run against the real amplifier; nothing in either may be able to
#   send a UPnP write. The type-level guarantee is the closed internal `ReadAction` enum; this script checks it and
#   backs it with a denylist. Run by scripts/verify.sh; exit 0 only when every gate passes.
# Context: every grep's status is captured: 1 = no match (clean), 0 = match (violation), anything else = gate failure.
#   Each gate checks that its scan directories exist and hold Swift files, and runs a positive control (in the real
#   tree, or inline where the tree has no instance). ReadAction's raw values are also asserted by a unit test over
#   the compiler-synthesised `ReadAction.allCases` (HegelStreamerTests); a hand-written `allCases` in HegelStreamer
#   is refused here. The denylist is a backstop and can be beaten on purpose; the runtime guard is issue #33.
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
# A write name as a whole literal ("SetVolume"), or inside one after '#', ':' or '<' ("...AVTransport:1#Play",
# "<u:SetVolume xmlns:u=...", "<SetVolume xmlns=...") ending at a non-identifier character, or any Set* action
# there (services and versions the list does not name).
WRITES="\"$NAMES\"|\"[^\"]*[#:<]$NAMES([^A-Za-z0-9_]|\")|\"[^\"]*[#:<]Set[A-Z]"
# A Unicode escape of any printable ASCII character (a letter, '_', or a delimiter such as '#', ':' or '<'), also in
# raw-string form ("\#u{..}"), spells a write name with no literal to match ("\u{53}etVolume", ":1\u{23}SetVolume").
ESCAPED_ASCII='\\#*u\{0*[2-7][0-9A-Fa-f]\}'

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
expect_no_match 'Unicode-escaped ASCII in HegelStreamer or hegelctl' -rnE --include='*.swift' "$ESCAPED_ASCII" Sources/HegelStreamer Sources/hegelctl
expect_no_match 'hand-written allCases in HegelStreamer (ReadActionTests needs the synthesised one)' -rnw --include='*.swift' 'allCases' Sources/HegelStreamer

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
expect_match 'default-namespace element control' -E "$WRITES" <<< 'x = "<SetVolume xmlns=\"urn\">"'
expect_match 'unlisted Set* action control' -E "$WRITES" <<< 'x = "urn:schemas-upnp-org:service:RenderingControl:2#SetStateVariables"'
expect_match 'Unicode-escape control' -E "$ESCAPED_ASCII" <<< 'x = "\u{53}etVolume"'
expect_match 'escaped-delimiter control' -E "$ESCAPED_ASCII" <<< 'x = "urn:x:1\u{23}SetVolume"'
expect_match 'raw-string escape control' -E "$ESCAPED_ASCII" <<< 'x = #"\#u{53}etVolume"#'
expect_no_match 'write action name in an app-linked target or App' -rnE --include='*.swift' "$WRITES" $APP_SIDE
expect_no_match 'Unicode-escaped ASCII in an app-linked target or App' -rnE --include='*.swift' "$ESCAPED_ASCII" $APP_SIDE
nonswift=$(find $APP_SIDE Sources/HegelStreamer Sources/hegelctl -type f \( -iname '*.m' -o -iname '*.mm' -o -iname '*.c' \
  -o -iname '*.cc' -o -iname '*.cpp' -o -iname '*.cxx' -o -iname '*.c++' -o -iname '*.h' -o -iname '*.hpp' -o -iname '*.s' \
  -o -iname '*.metal' \)) || fail "find failed while looking for non-Swift sources"
[ -z "$nonswift" ] || fail "non-Swift source in an app-linked target (the denylist scans Swift only): $nonswift"
expect_match 'SOAPACTION in Sources/HegelStreamer (control for the SOAP pattern)' -rniE --include='*.swift' 'soapaction' Sources/HegelStreamer
expect_no_match 'an app-linked target or App composes SOAP itself' -rniE --include='*.swift' 'SOAP\.|SOAPClient|soapaction' $APP_SIDE
echo "streamer-gates: G-RO app side ok (HegelProtocol, HegelClient, HegelDiscovery, HegelRemoteCore, App)"
