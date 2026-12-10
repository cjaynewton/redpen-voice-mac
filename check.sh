#!/bin/zsh
# Runs every automatic check and stops on the first failure. build.sh calls this before building,
# so nothing gets installed or signed unless all checks pass (D-2668).
#   1. swift run redpen-voice-test   the check program (about 2,200 checks)
#   2. swift run redpen-voice-test --media-delivery   the delivery and text-box checks (about 330)
#   3. swift test                    the XCTest suite in Tests/
# About 1.5 minutes from a clean copy, under 30 seconds when already built.
cd "${0:A:h}"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
LOG=$(mktemp -t redpen-voice-checks)

fail() {
  echo ""
  echo "STOPPED: $1"
  echo "Nothing was built, signed or installed."
  if grep -qE '^FAIL |error:' "$LOG"; then
    echo "What failed:"
    grep -E '^FAIL |error:' "$LOG" | sed 's/\x1b\[[0-9;]*m//g' | head -20
  else
    echo "Last lines of the output:"
    tail -25 "$LOG"
  fi
  echo "Full output: $LOG"
  exit 1
}

echo "Running checks (swift run redpen-voice-test)..."
swift run redpen-voice-test >"$LOG" 2>&1 || fail "the check program failed or did not build."
summary=$(grep -E '^[0-9]+ passed, [0-9]+ failed$' "$LOG" | tail -1)
[[ "$summary" =~ '^[1-9][0-9]* passed, 0 failed$' ]] || fail "the check program ran no checks, reported failures, or printed no summary."
echo "  $summary"

# The delivery and text-box checks run only with this flag (the run above exits before them otherwise).
echo "Running delivery checks (swift run redpen-voice-test --media-delivery)..."
swift run redpen-voice-test --media-delivery >>"$LOG" 2>&1 || fail "the delivery checks failed or did not build."
summary=$(grep -E '^[0-9]+ passed, [0-9]+ failed \(simulated' "$LOG" | tail -1)
[[ "$summary" =~ '^[1-9][0-9]* passed, 0 failed \(simulated' ]] || fail "the delivery suite ran no checks, reported failures, or printed no summary."
echo "  ${summary%% \(*}"

echo "Running tests (swift test)..."
swift test >>"$LOG" 2>&1 || fail "swift test failed or did not build."
summary=$(grep -E 'Executed [1-9][0-9]* tests?, with 0 failures' "$LOG" | tail -1 | sed 's/^[[:space:]]*//')
[[ -n "$summary" ]] || fail "swift test ran no tests or printed no summary."
echo "  $summary"
rm -f "$LOG"
echo "All checks passed."
