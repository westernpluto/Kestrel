#!/bin/bash
# Builds and runs the live soak test (Tests/LiveSoak.swift) against real Twitch channels.
# Usage: Tests/live-soak.sh [CHANNELS] [SECONDS] [login ...]
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${TMPDIR:-/tmp}/kestrel-soak"
mkdir -p "$OUT"
cp Tests/LiveSoak.swift "$OUT/main.swift"
swiftc -swift-version 5 -O Sources/Core/*.swift Sources/Twitch/*.swift "$OUT/main.swift" -o "$OUT/live-soak" 2>&1 | grep -E " error:" || true
"$OUT/live-soak" "$@"
