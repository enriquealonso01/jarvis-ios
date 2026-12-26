#!/bin/bash
# The message journeys (qa/maestro/session, flows 16 to 20) in one appearance, each on its own so
# a hung one costs its eight minutes and not the run. A failed journey gets TRIES tries in all.
#
#   ci/session_journeys.sh <simulator-udid> <light|dark> [tries] [flow name pattern]
#
# Needs the app installed and signed in, and scripts/local-hermes --jarvis with its stub bridge.
set -uo pipefail
UDID="$1"; LOOK="$2"; TRIES="${3:-1}"; PATTERN="${4:-*}"
OUT="$PWD/qa-out"; FLOWS="$PWD/qa/maestro/session"; STATUS=0
xcrun simctl ui "$UDID" appearance "$LOOK"
mkdir -p "$OUT"; cd "$OUT" || exit 1
for FLOW in "$FLOWS"/$PATTERN.yaml; do
  NAME="$(basename "$FLOW" .yaml)-$LOOK"
  for TRY in $(seq 1 "$TRIES"); do
    echo "== $NAME, try $TRY, $(date -u +%T)"
    # macOS has no timeout(1): perl's alarm ends Maestro after eight minutes.
    if perl -e 'alarm shift; exec @ARGV' 480 maestro --device "$UDID" test -e LOOK="$LOOK" \
      --format junit --output "$OUT/report-session-$NAME-$TRY.xml" \
      --test-output-dir "$OUT/maestro-session/$NAME-$TRY" "$FLOW"; then
      continue 2
    fi
  done
  echo "FINAL-FAILED: $NAME"; STATUS=1
done
xcrun simctl ui "$UDID" appearance light
exit "$STATUS"
