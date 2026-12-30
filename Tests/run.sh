#!/bin/bash
# Builds and runs the core tests on Linux or macOS (needs a host Swift toolchain). Run it before
# pushing: GitHub doesn't. KESTREL_JOBS sets how many tests run at once (default 8).
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${TMPDIR:-/tmp}/kestrel-tests"
FIXTURE=Tests/Fixtures/usher_v2_master.m3u8
rm -rf "$OUT/logs"
mkdir -p "$OUT/logs"
cp Tests/CoreTests.swift "$OUT/main.swift"

# On a Mac, also: the watch player's video files opened with Apple's own AVFoundation.
AVCHECK=""
if [ "$(uname)" = Darwin ]; then
  (swiftc -swift-version 5 -suppress-warnings -parse-as-library Sources/Core/*.swift Sources/Twitch/*.swift Tests/AVCheck.swift -o "$OUT/avcheck" &&
    "$OUT/avcheck" Tests/Fixtures) > "$OUT/avcheck.log" 2>&1 &
  AVCHECK=$!
fi

swiftc -swift-version 5 -suppress-warnings -O -wmo Sources/Core/*.swift Sources/Twitch/*.swift "$OUT/main.swift" Tests/StressTests.swift -o "$OUT/core-tests"
COUNT="$("$OUT/core-tests" "$FIXTURE" count)"
seq 0 $((COUNT - 1)) | xargs -P "${KESTREL_JOBS:-8}" -I{} bash -c '"$0" "$1" {} > "$2/{}.log" 2>&1 || touch "$2/{}.failed"' "$OUT/core-tests" "$FIXTURE" "$OUT/logs"

FAILED=0
for ((i = 0; i < COUNT; i++)); do
  # (A test that crashed never gets to its last line, the number of checks.)
  if [ -e "$OUT/logs/$i.failed" ] || ! grep -q ' checks, 0 failures$' "$OUT/logs/$i.log"; then
    FAILED=$((FAILED + 1))
    echo "Test $i failed:"
    tail -20 "$OUT/logs/$i.log"
  fi
done
if [ -n "$AVCHECK" ] && ! wait "$AVCHECK"; then
  FAILED=$((FAILED + 1))
  echo "The watch's video files failed:"
  tail -20 "$OUT/avcheck.log"
fi
echo "$COUNT tests, $(cat "$OUT"/logs/*.log | awk '/ checks, [0-9]+ failures$/ { n += $1 } END { print n + 0 }') checks, $FAILED failed"
[ "$FAILED" -eq 0 ]
