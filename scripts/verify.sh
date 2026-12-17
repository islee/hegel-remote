#!/usr/bin/env bash
# verify.sh: the repo's full verify oracle. Exit 0 only when every step passes.
#
# Purpose: one command for "is this tree mergeable": package build with warnings as errors, package tests, both apps,
#   the iOS test bundle compiled, the Mac test bundle run, each test run checked against a ratcheted count floor.
# Context: no CI exists; the merging agent runs this through ~/.claude/scripts/oracle-run.sh. About 5 min cold, most of
#   it in the Mac `xcodebuild test`. A heavy suite: one at a time on the development Mac (`local-capacity --for suite`).
#   Floors live in scripts/test-floor; a PR that adds tests raises them in the same diff. Counts are the swift-testing
#   "Test run with N tests" lines; XCTest's "Executed N tests" is not used (the suites are swift-testing, it reads 0).
#   The iOS bundle is compiled with build-for-testing, never run: the simulator test runner hangs under Xcode 26.6 here.
set -euo pipefail
cd "$(dirname "$0")/.."
logs=.build/verify
mkdir -p "$logs"

floor_of() {
  awk -v k="$1" '$1 == k { print $2; found = 1 } END { if (!found) exit 1 }' scripts/test-floor
}
count_tests() {
  local n
  n=$(grep -Eo 'Test run with [0-9]+ tests?' "$1" | awk '{ s += $4; c++ } END { if (c == 0) exit 1; print s }') || return 1
  printf '%s\n' "$n"
}
check_floor() {  # <floor name> <log>
  local want got
  want=$(floor_of "$1") || { echo "verify: FAIL no floor '$1' in scripts/test-floor" >&2; exit 1; }
  got=$(count_tests "$2") || { echo "verify: FAIL no 'Test run with N tests' line in $2" >&2; exit 1; }
  if [ "$got" -lt "$want" ]; then echo "verify: FAIL $1 ran $got tests, floor $want" >&2; exit 1; fi
  echo "verify: $1 ran $got tests (floor $want)"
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
echo
echo "verify: OK"
