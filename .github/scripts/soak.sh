#!/bin/bash
# Simulator soak: Kestrel plays a live stream on an iPhone simulator for SOAK_SECONDS, goes to
# the background and back half way, and its activity log is checked: the app still running,
# pictures decoding, no stall that lasts. Writes soak/soak.log and soak/summary.txt.
set -uo pipefail
SECONDS_TOTAL="${SOAK_SECONDS:-600}"
LOGIN="${SOAK_LOGIN:-}"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' build-sim/Kestrel.app/Info.plist)"
mkdir -p soak
# A simulator: the newest iOS that can run a regular iPhone, and the newest such iPhone (tried in
# turn until one is made).
xcrun simctl list runtimes -j > soak/runtimes.json
xcrun simctl list devicetypes -j > soak/devicetypes.json
CANDIDATES="$(python3 - <<'PY'
import json
rs = [r for r in json.load(open("soak/runtimes.json"))["runtimes"] if r.get("platform") == "iOS" and r.get("isAvailable")]
types = [t for t in json.load(open("soak/devicetypes.json"))["devicetypes"]
         if t["name"].startswith("iPhone") and "duo" not in t["name"].lower()]
rs.sort(key=lambda r: [int(x) for x in r["version"].split(".")], reverse=True)
for r in rs:
    supported = [t["identifier"] for t in r.get("supportedDeviceTypes", [])]
    pool = [t["identifier"] for t in types if not supported or t["identifier"] in supported]
    for t in reversed(pool[-6:]):
        print(r["identifier"], t)
PY
)"
UDID=""
while read -r RUNTIME TYPE; do
  [ -n "$RUNTIME" ] || continue
  if UDID="$(xcrun simctl create soak "$TYPE" "$RUNTIME" 2>/dev/null)"; then break; fi
  UDID=""
done <<< "$CANDIDATES"
if [ -z "$UDID" ]; then
  echo "SOAK FAILED: no simulator could be made"
  exit 1
fi
echo "==> $TYPE on $RUNTIME, $SECONDS_TOTAL s"
xcrun simctl boot "$UDID"
xcrun simctl bootstatus "$UDID" -b
xcrun simctl install "$UDID" build-sim/Kestrel.app
ARGS=(-KestrelShow soak)
[ -n "$LOGIN" ] && ARGS+=(-KestrelSoakLogin "$LOGIN")
# Faults on purpose (quality switches, stalled downloads): what follows them shows in the log.
[ -n "${SOAK_FAULTS:-}" ] && ARGS+=(-KestrelFault "$SOAK_FAULTS")
if ! xcrun simctl launch --terminate-running-process "$UDID" "$BUNDLE_ID" "${ARGS[@]}"; then
  echo "SOAK FAILED: the app didn't launch"
  exit 1
fi
HALF=$((SECONDS_TOTAL / 2))
sleep "$HALF"
echo "==> To the background for 15 s (Settings opened), then back"
xcrun simctl launch "$UDID" com.apple.Preferences >/dev/null 2>&1 || true
sleep 15
xcrun simctl launch "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
sleep $((SECONDS_TOTAL - HALF))
# Still running? (A crash ends the process.)
RUNNING=no
xcrun simctl spawn "$UDID" launchctl list 2>/dev/null | grep -q "$BUNDLE_ID" && RUNNING=yes
DATA="$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data 2>/dev/null)"
cp "$DATA/Documents/tour/soak.log" soak/soak.log 2>/dev/null || echo "(no log written)" > soak/soak.log
# Crash reports for the app, if any.
find ~/Library/Logs/DiagnosticReports -name "Kestrel*" -newer build-sim/Kestrel.app -exec cp {} soak/ \; 2>/dev/null || true
python3 - "$RUNNING" <<'PY'
import re, sys
running = sys.argv[1] == "yes"
log = open("soak/soak.log", encoding="utf-8", errors="replace").read().splitlines()
def count(pattern): return sum(1 for line in log if re.search(pattern, line))
started = count(r"Kestrel player: started ")
undecoded = count(r"didn't decode")
stalls = count(r"ran out of video")
long_stalls = [l for l in log if (m := re.search(r"playing again after ([0-9.]+) s", l)) and float(m.group(1)) > 5]
resyncs = count(r"the sound was .* off the picture")
faults = count(r"Fault on purpose")
half = count(r"went on without it")
summary = [
  f"app still running: {'yes' if running else 'NO'}",
  f"starts: {started}",
  f"frames that didn't decode (lines): {undecoded}",
  f"stalls: {stalls} (over 5 s: {len(long_stalls)})",
  f"segment ends cut short: {half}",
  f"sound put back on the picture: {resyncs}",
  f"faults on purpose: {faults}",
] + [
  "didn't decode: " + l.split("didn't decode ", 1)[1] for l in log if "didn't decode" in l
]
open("soak/summary.txt", "w").write("\n".join(summary) + "\n")
print("\n".join(summary))
problems = []
if not running: problems.append("the app stopped (crashed?)")
if started == 0: problems.append("playback never started")
if undecoded > 3: problems.append(f"{undecoded} lines of frames that didn't decode")
if len(long_stalls) > 2: problems.append(f"{len(long_stalls)} stalls over 5 s")
if problems:
  print("SOAK FAILED: " + "; ".join(problems))
  sys.exit(1)
print("SOAK OK")
PY
