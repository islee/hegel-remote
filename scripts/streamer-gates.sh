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
#   is refused here. The string denylist is a backstop, not a proof (concatenation, implicit raw values outside
#   ReadAction and multi-line literals pass it), and it is FROZEN (owner, 2026-12-18): it gets no new pattern, and a
#   bypass found from now on deletes it, never a patch. The runtime guard is EgressPolicy (Sources/HegelStreamer), run
#   by both read senders; G-ID below is a network-API tripwire (not a proof). Since WS4 the apps send UPnP writes
#   through exactly one file, the play guard's RendererTransport.swift: it is exempt by full path from the two frozen
#   app-side lines, allowlisted in three G-ID rows, and its permit and own-session tokens get G-ID rows of their own.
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
# WS4 (Revision 2): the renderer writer is the one file that legitimately holds write names and SOAP composition. It is
# exempted from the two frozen app-side lines by its full path (a post-filter on grep -rn output, never --exclude by
# basename); the patterns are unchanged. The exempt file must itself match (the control): a stale exemption fails.
WRITER=Sources/HegelRemoteCore/Streamer/RendererTransport.swift
expect_no_match_except() {  # <what> <exempt path> <grep -rn args...>
  local what=$1 exempt=$2 rc=0 hits bad; shift 2
  hits=$(grep "$@") || rc=$?
  [ "$rc" -le 1 ] || fail "$what (grep exit $rc)"
  printf '%s\n' "$hits" | awk -F: -v ok="$exempt" '$1 == ok { found = 1 } END { exit !found }' \
    || fail "positive control: $what: the unfiltered grep does not hit the exempt $exempt (drop the exemption)"
  bad=$(printf '%s\n' "$hits" | awk -F: -v ok="$exempt" 'NF > 1 && $1 != ok')
  [ -z "$bad" ] || fail "$what: $bad"
}

# FROZEN (owner, 2026-12-18): see the header.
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

# FROZEN (owner, 2026-12-18): see the header.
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
# FROZEN (owner, 2026-12-18): see the header.
expect_no_match_except 'write action name in an app-linked target or App' "$WRITER" -rnE --include='*.swift' "$WRITES" $APP_SIDE
expect_no_match 'Unicode-escaped ASCII in an app-linked target or App' -rnE --include='*.swift' "$ESCAPED_ASCII" $APP_SIDE
nonswift=$(find $APP_SIDE Sources/HegelStreamer Sources/hegelctl -type f \( -iname '*.m' -o -iname '*.mm' -o -iname '*.c' \
  -o -iname '*.cc' -o -iname '*.cpp' -o -iname '*.cxx' -o -iname '*.c++' -o -iname '*.h' -o -iname '*.hpp' -o -iname '*.s' \
  -o -iname '*.metal' \)) || fail "find failed while looking for non-Swift sources"
[ -z "$nonswift" ] || fail "non-Swift source in an app-linked target (the denylist scans Swift only): $nonswift"
expect_match 'SOAPACTION in Sources/HegelStreamer (control for the SOAP pattern)' -rniE --include='*.swift' 'soapaction' Sources/HegelStreamer
expect_no_match_except 'an app-linked target or App composes SOAP itself' "$WRITER" -rniE --include='*.swift' 'SOAP\.|SOAPClient|soapaction' $APP_SIDE
echo "streamer-gates: G-RO app side ok (HegelProtocol, HegelClient, HegelDiscovery, HegelRemoteCore, App)"
# --- G-ID: network-API tripwire (write-guard-study design G; owner, 2026-12-18) --------------------------------
# Which files may name a network, header or SOAP-composer API, so that a new network site is a reviewed decision.
# A TRIPWIRE for honest code, not a proof: an identifier cannot be concatenated or escaped, but the rows enumerate
# known APIs, and code written to evade them (a deprecated API, indirection) is out of scope (owner residual
# "deliberate in-process code"). The proof is runtime EgressPolicy in both read senders plus compiler access control
# (private sessions, `package` with hegelctl packageAccess:false). A hit outside a row's files fails until a reviewed
# row names the file (a gate edit: owner ask). Comments count. A stale row fails. Scan list hard-coded (issue #40).
ID_SCAN="Sources/HegelProtocol Sources/HegelClient Sources/HegelDiscovery Sources/HegelStreamer Sources/HegelRemoteCore Sources/hegelctl App"
for d in $ID_SCAN; do need_swift_dir "$d"; done
id_rows=0
id_row() {  # <rule> <ERE> [allowed file...], over $ID_SCAN
  id_row_in "$ID_SCAN" "$@"
}
id_row_in() {  # <scan list> <rule> <ERE> [allowed file...]
  local scan=$1 rule=$2 re=$3 rc=0 hits bad f; shift 3
  hits=$(grep -rnE --include='*.swift' "$re" $scan) || rc=$?
  [ "$rc" -le 1 ] || fail "G-ID $rule: grep exit $rc"
  bad=$(printf '%s\n' "$hits" | awk -F: -v ok=" $* " 'NF > 1 && index(ok, " " $1 " ") == 0')
  [ -z "$bad" ] || fail "G-ID $rule: identifier outside its allowlisted files (send through a read sender, or add a reviewed row: owner ask): $bad"
  for f in "$@"; do
    rc=0; grep -qE "$re" "$f" || rc=$?
    [ "$rc" -eq 0 ] || fail "G-ID $rule: allowlisted file $f does not match (grep exit $rc): shrink the row"
  done
  id_rows=$((id_rows + 1))
}
IMPORT='\bimport[[:space:]]+([a-z]+[[:space:]]+)?'
NOWHERE="\bNWListener|\baddValue\(|\bhttpAdditionalHeaders\b|\bNSMutableURLRequest\b|\bNSClassFromString\b|\bobjc_getClass\b|\bdlsym\b|\bdlopen\b|\bCF[A-Za-z]*Stream|\bCFHTTPMessage|\bCFSocket|\bsocket[[:space:]]*\(|\bNSURLConnection\b|getInputStream|\bnw_[a-z_]+|\bgetStreamsToHost\b|\bWKWebView\b|${IMPORT}WebKit\b"
for sample in 'let l = try NWListener(using: .tcp)' 'r.addValue("a", forHTTPHeaderField: "b")' 'c.httpAdditionalHeaders = [:]' \
  'let r = NSMutableURLRequest()' 'let c: AnyClass? = NSClassFromString("X")' 'let c = objc_getClass("X")' 'let f = dlsym(h, "x")' \
  'let h = dlopen(nil, 0)' 'CFStreamCreatePairWithSocketToHost(nil, h, 1, &r, &w)' 'let m = CFHTTPMessageCreateRequest(nil, a, b, c)' \
  'let s = CFSocketCreate(nil, 0, 0, 0, 0, nil, nil)' 'let fd = socket(AF_INET, SOCK_STREAM, 0)' \
  'Stream.getStreamsToHost(withName: h, port: 1, inputStream: &i, outputStream: &o)' 'let w = WKWebView()' '@preconcurrency import WebKit' \
  'let fd = socket (AF_INET, SOCK_STREAM, 0)' 'let c = NSURLConnection(request: r, delegate: nil)' 'let s = try t.getInputStream()' \
  'let c = nw_connection_create(e, p)'; do
  expect_match "G-ID nowhere control: $sample" -E "$NOWHERE" <<< "$sample"
done
for sample in 'import struct Network.NWConnection' 'internal import Network' 'public import Network' 'package import Network' \
  '@_spi(X) import Network' 'import Foundation; import Network'; do
  expect_match "G-ID network-framework control: $sample" -E "${IMPORT}Network\b" <<< "$sample"
done
expect_no_match 'G-ID network-framework negative control: import NetworkExtras' -E "${IMPORT}Network\b" <<< 'import NetworkExtras'
id_row session '\bURLSession\b' Sources/HegelStreamer/StreamerHTTP.swift Sources/HegelRemoteCore/HTTPClient.swift "$WRITER"
id_row network-framework "${IMPORT}Network\b" Sources/HegelClient/Transport.swift Sources/HegelDiscovery/AmpDiscovery.swift
id_row tcp-connection '\bNWConnection' Sources/HegelClient/Transport.swift Sources/HegelDiscovery/AmpDiscovery.swift
id_row header-set 'forHTTPHeaderField' Sources/HegelStreamer/StreamerHTTP.swift Sources/HegelRemoteCore/HTTPClient.swift Sources/HegelRemoteCore/Playback/PlexampDriver.swift "$WRITER"
id_row header-read-all '\ballHTTPHeaderFields\b' Sources/HegelStreamer/EgressPolicy.swift
id_row soap-envelope '\bSOAP\.envelope\b' Sources/HegelStreamer/StreamerHTTP.swift Sources/HegelStreamer/EgressPolicy.swift "$WRITER"
id_row nowhere "$NOWHERE"
# WS4 tokens (Revision 2, replacing G-TOKEN): a PlayPermit is constructed only in PlayGuard.swift, an OwnSession only in
# PushLedger.swift, and neither type is extended anywhere (an extension initializer could assign its stored property).
# Tests are scanned too. `.init(...)` by inference is not grep-visible; the fileprivate init makes it a compile error.
TOKEN_SCAN="$ID_SCAN Tests"
need_swift_dir Tests/HegelRemoteCoreTests
id_row_in "$TOKEN_SCAN" play-permit-init '\bPlayPermit\(' Sources/HegelRemoteCore/Streamer/PlayGuard.swift
id_row_in "$TOKEN_SCAN" own-session-init '\bOwnSession\(' Sources/HegelRemoteCore/Streamer/PushLedger.swift
expect_match 'G-ID token-extension control' -E '\bextension[[:space:]]+([A-Za-z0-9_]+\.)?(PlayPermit|OwnSession)\b' <<< 'extension HegelRemoteCore.PlayPermit {'
id_row_in "$TOKEN_SCAN" token-extension '\bextension[[:space:]]+([A-Za-z0-9_]+\.)?(PlayPermit|OwnSession)\b'
echo "streamer-gates: G-ID ok ($id_rows rows)"
