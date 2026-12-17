#!/usr/bin/env bash
# verify.sh: the repo's full verify oracle. Exit 0 only when every step passes.
#
# Purpose: one command for "is this tree mergeable": package build with warnings as errors, package tests, both apps,
#   the iOS test bundle compiled, the Mac test bundle run, each test run checked against a ratcheted count floor.
# Context: run it before every merge. About 5 min cold, most of it in the Mac `xcodebuild test`; it is a heavy suite,
#   so run one at a time. Floors live in scripts/test-floor as `<name> <min tests> <test runs>`: a PR that adds tests
#   raises the minimum in the same diff. Counts are the swift-testing "Test run with N tests" lines (one per test
#   target); XCTest's "Executed N tests" is not used (the suites are swift-testing, it reads 0). The number of run
#   lines must match exactly, so a dropped test target fails even when the total still meets the minimum.
#   The iOS bundle is compiled with build-for-testing, never run: the simulator test runner hangs under Xcode 26.6.
set -euo pipefail
cd "$(dirname "$0")/.."
logs=.build/verify
mkdir -p "$logs"

floor_of() {  # <name> -> "<min> <runs>"; fails on a missing, duplicate or malformed entry
  awk -v k="$1" '$1 == k { n++; v = $2 " " $3; ok = ($2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && NF == 3) }
    END { if (n != 1 || !ok) exit 1; print v }' scripts/test-floor
}
count_tests() {  # <log> -> "<total> <runs>"
  grep -Eo 'Test run with [0-9]+ tests?' "$1" | awk '{ s += $4; c++ } END { if (c == 0) exit 1; print s " " c }'
}
check_floor() {  # <floor name> <log>
  local floor want runs got seen
  floor=$(floor_of "$1") || { echo "verify: FAIL missing, duplicate or malformed floor '$1' in scripts/test-floor" >&2; exit 1; }
  want=${floor% *}; runs=${floor#* }
  got=$(count_tests "$2") || { echo "verify: FAIL no 'Test run with N tests' line in $2" >&2; exit 1; }
  seen=${got#* }; got=${got% *}
  if [ "$seen" -ne "$runs" ]; then echo "verify: FAIL $1 printed $seen test runs, expected $runs" >&2; exit 1; fi
  if [ "$got" -lt "$want" ]; then echo "verify: FAIL $1 ran $got tests, floor $want" >&2; exit 1; fi
  echo "verify: $1 ran $got tests in $seen runs (floor $want)"
}
step() { echo; echo "== $*"; }

step "swift build (package, warnings are errors)"
swift build --build-tests -Xswiftc -warnings-as-errors
step "swift test"
swift test 2>&1 | tee "$logs/swift-test.log"
check_floor swift-test "$logs/swift-test.log"
step "xcodegen"
xcodegen generate
step "iOS app"
xcodebuild -scheme HegelRemote -destination 'generic/platform=iOS Simulator' build CODE_SIGNING_ALLOWED=NO
step "iOS test bundle (compile only)"
xcodebuild -scheme HegelRemote -destination 'generic/platform=iOS Simulator' build-for-testing CODE_SIGNING_ALLOWED=NO
step "Mac app"
xcodebuild -scheme HegelRemoteMac -destination 'platform=macOS' build CODE_SIGNING_ALLOWED=NO
step "Mac tests"
xcodebuild test -scheme HegelRemoteMac -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO 2>&1 | tee "$logs/xcodebuild-mac.log"
check_floor xcodebuild-mac "$logs/xcodebuild-mac.log"
step "streamer gates"
bash scripts/streamer-gates.sh
echo
echo "verify: OK"
