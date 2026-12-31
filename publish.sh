#!/bin/bash
# Tests Kestrel, builds the iPhone (with its watch app), Mac and Apple TV apps on this Mac, and puts them
# on GitHub as the latest testing build. Nothing runs on GitHub. Nothing is pushed or uploaded
# unless every test passes and every app builds.
#   ./publish.sh             test, build, push testing and publish
#   ./publish.sh --dry-run   test and build only; the files are left in dist/
# Needs Xcode 27.1 or later and GitHub's gh, signed in to an account that can push here.
# The apps are signed ad hoc, with no identity: whoever installs one signs it themselves.
# (The Android and Windows apps aren't built here: see .github/workflows/build.yml.)
set -euo pipefail
cd "$(dirname "$0")"
PATH="$PATH:/usr/local/bin:/opt/homebrew/bin"
REPO=westernpluto/Kestrel
TAG=testing-latest
URL="https://github.com/$REPO/releases/download/$TAG"
DRY=0
[ "${1:-}" = --dry-run ] && DRY=1
fail() { echo "Not published: $1" >&2; exit 1; }

command -v gh >/dev/null || fail "GitHub's command-line tool is missing (https://cli.github.com)."
[ "$(git branch --show-current)" = testing ] || fail "switch to the testing branch first."
[ -z "$(git status --porcelain)" ] || fail "commit your changes first (the build must match a commit)."
case "$(gh repo view "$REPO" --json viewerPermission -q .viewerPermission 2>/dev/null)" in
ADMIN | MAINTAIN | WRITE) ;;
*) fail "gh isn't signed in to an account that can publish here (try: gh auth switch --user westernpluto)." ;;
esac
git fetch -q origin testing "+refs/tags/$TAG:refs/tags/$TAG"
git merge-base --is-ancestor origin/testing HEAD || fail "GitHub has commits this Mac doesn't (git pull first)."

# One up from the build that's published, so AltStore and SideStore offer it as an update.
LAST="$(gh release download "$TAG" --repo "$REPO" -p source.json -O - | python3 -c 'import json, sys; print(json.load(sys.stdin)["apps"][0]["versions"][0]["buildVersion"])')"
export BUILD_NUMBER=$((LAST + 1))
export VERSION="1.0.$BUILD_NUMBER"
GITHUB_SHA="$(git rev-parse HEAD)"
export GITHUB_SHA

echo "==> Kestrel $VERSION: tests, iPhone, Mac and Apple TV at once (a few minutes)"
rm -rf dist
mkdir -p dist/logs
./Tests/run.sh > dist/logs/tests.log 2>&1 & TESTS=$!
./build.sh > dist/logs/iphone.log 2>&1 & IPHONE=$!
./build-tv.sh > dist/logs/tv.log 2>&1 & TV=$!
./build-mac.sh > dist/logs/mac.log 2>&1 & MAC=$!
BAD=""
wait $TESTS || BAD="$BAD tests"
wait $IPHONE || BAD="$BAD iphone"
wait $TV || BAD="$BAD tv"
wait $MAC || BAD="$BAD mac"
tail -1 dist/logs/tests.log
for part in $BAD; do
  echo "--- $part (all of it: dist/logs/$part.log)"
  grep -E 'error:|FAIL|failed' "dist/logs/$part.log" | head -20 || tail -20 "dist/logs/$part.log"
done
[ -z "$BAD" ] || fail "failed:$BAD."
# (build.sh carries on without the watch app if that doesn't build.)
[ -d build/Payload/Kestrel.app/Watch/KestrelWatch.app ] || fail "the watch app didn't build (dist/logs/iphone.log)."
for app in build/Payload/Kestrel.app build-tv/Payload/Kestrel.app build-mac/Kestrel.app; do
  # (Read whole first: a pipe that grep closes early counts as a failure.)
  signature="$(codesign -dvv "$app" 2>&1)" || fail "$app has no valid signature."
  case "$signature" in
  *Authority=*) fail "$app is signed with an identity; it should have none." ;;
  *Signature=adhoc*) ;;
  *) fail "$app isn't signed ad hoc." ;;
  esac
done
cp build/Kestrel.ipa dist/Kestrel.ipa
cp build-tv/Kestrel-tv.ipa dist/Kestrel-TV.ipa
# (Never without its sandbox: outside it, "Reset Kestrel" and everything else would be loose in the
# person's own folders.)
entitlements="$(codesign -d --entitlements - build-mac/Kestrel.app 2>/dev/null)"
case "$entitlements" in *com.apple.security.app-sandbox*) ;; *) fail "the Mac app isn't sandboxed." ;; esac
cp build-mac/Kestrel-Mac.zip dist/Kestrel-Mac.zip

# What changed in the apps since the last testing build.
notes() { git log --no-merges --format='%s%n%n%b' "$@" -- Sources Resources | grep -v -e '^Co-Authored-By:' -e '^Claude-Session:' -e '^\[skip ci\]$' | cat -s; }
notes "$TAG..HEAD" > dist/logs/notes.txt || true
[ -s dist/logs/notes.txt ] || notes -1 HEAD > dist/logs/notes.txt
python3 .github/altstore-source.py "$VERSION" "$BUILD_NUMBER" dist/Kestrel.ipa "$URL/Kestrel.ipa" dist/logs/notes.txt dist/source.json
{
  echo "Build $VERSION of the testing branch."
  echo
  echo "**AltStore / SideStore source:** \`$URL/source.json\`"
  echo
  echo "| File | For |"
  echo "|---|---|"
  echo "| \`Kestrel.ipa\` | iPhone and iPad (iOS 16+), with the Apple Watch app |"
  echo "| \`Kestrel-Mac.zip\` | Mac with Apple silicon (macOS 13+): unzip, move Kestrel to Applications. The first time, macOS asks: allow it in System Settings, Privacy & Security, Open Anyway |"
  echo "| \`Kestrel-TV.ipa\` | Apple TV |"
  echo "| \`Kestrel.apk\` | Android 8.0+ |"
  echo "| \`Kestrel-Windows.msi\` | Windows 10 and 11 (64-bit): run it to install |"
  echo "| \`Kestrel-Windows-portable.zip\` | Windows without installing: unzip, run \`Kestrel.exe\` |"
  echo
  echo "The Android and Windows apps are updated separately, so theirs can be older builds."
  echo
  echo "## This build"
  echo
  cat dist/logs/notes.txt
} > dist/logs/body.md

if [ $DRY = 1 ]; then
  echo "==> Dry run: nothing pushed or uploaded. The files are in dist/."
  exit 0
fi

echo "==> Publishing"
[ "$(git rev-parse HEAD)" = "$GITHUB_SHA" ] && [ -z "$(git status --porcelain)" ] || fail "the code changed while it was building; run it again."
git push -q origin "$GITHUB_SHA:refs/heads/testing"
git tag -f "$TAG" "$GITHUB_SHA" >/dev/null
git push -q -f origin "refs/tags/$TAG"
# (The update feed last: it never offers a build that isn't there yet.)
for file in dist/Kestrel.ipa dist/Kestrel-TV.ipa dist/Kestrel-Mac.zip dist/source.json; do
  gh release upload "$TAG" "$file" --repo "$REPO" --clobber || gh release upload "$TAG" "$file" --repo "$REPO" --clobber ||
    fail "$file didn't upload, and the old one may be gone. Run this again."
done
gh release edit "$TAG" --repo "$REPO" --prerelease --notes-file dist/logs/body.md >/dev/null

# What GitHub has is what was built here.
for file in Kestrel.ipa Kestrel-TV.ipa Kestrel-Mac.zip source.json; do
  here="sha256:$(shasum -a 256 "dist/$file" | cut -d' ' -f1)"
  there="$(gh release view "$TAG" --repo "$REPO" --json assets -q ".assets[] | select(.name == \"$file\") | .digest")"
  [ "$here" = "$there" ] || fail "$file on GitHub isn't the one built here. Run this again."
done
echo "==> Published Kestrel $VERSION: https://github.com/$REPO/releases/tag/$TAG"
