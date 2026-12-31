# Kestrel

An ad-free, low-latency Twitch client for **iPhone**, **Apple TV** and **Android**.

**[Download the latest release](../../releases/latest)**

## Features

- **No ads:** when Twitch puts an ad into a stream, the same stream without it takes over, in full quality, and nothing is played twice or skipped. The copies come through volunteers' servers (most are ReYohoho's relays in Russia); your own proxy, or only Twitch itself, are choices in Settings. Subscribed or on Turbo, it's straight from Twitch.
- **Close to live:** Kestrel's own player plays each segment as it's made, about a second behind live, steering its speed to stay there. It adapts to weak connections.
- **Chat:** Twitch, 7TV, BTTV and FFZ emotes (animated), badges, recent messages, an emote picker, autocomplete, and Twitch's GIFs for Tier 2/3 subs.
- **Multi-view:** up to six streams at once, in one Picture in Picture window with play/pause.
- **Player:** mini player, Picture in Picture, AirPlay, background audio, rewind live streams, mute (other apps' sound plays on), a sleep timer, and an audio compressor. In full screen, swipe up for who else is live. With a keyboard: Space, arrows, F, M and Esc.
- **VODs:** 0.5× to 2× speed, double-tap a side to skip 10 seconds, hold for 2×, resume where you left off (synced with Twitch), chat replay, muted parts skipped.
- **Recordings:** record a stream now or whenever a channel goes live, and download VODs to watch offline.
- **Your account:** sign in with Twitch to chat, follow, and see your follows. Get alerts when they go live.
- **Mac:** the whole app in a window of its own, for Macs with Apple silicon: real full screen (F), the pointer brings up the controls, arrow keys for the volume and for skipping. Signing in opens Twitch in your browser.
- **iPhone Duo:** layouts for both displays, either way up, and folded part-way: propped up, the picture is on top and the controls and chat on the half that lies flat.

## Install

| File | For |
|---|---|
| `Kestrel-<version>.ipa` | iPhone and iPad, iOS 16+. Sideload with SideStore, AltStore, Feather or TrollStore. |
| `Kestrel-Mac.zip` (testing builds) | Mac with Apple silicon, macOS 13+. Unzip and move Kestrel to Applications; the first time, allow it under System Settings → Privacy & Security → Open Anyway. |
| `Kestrel-TV-<version>.ipa` | Apple TV. Sideload the same way. |
| `Kestrel-<version>.apk` | Android 8.0+. Open it on the phone to install. See [android/README.md](android/README.md). |

Builds between releases are on the [latest testing build](../../releases/tag/testing-latest) page.

## Build

- **Testing build:** `./publish.sh` on a Mac tests, builds and publishes the iPhone, Apple Watch, Mac and Apple TV apps (`--dry-run` to only test and build). Nothing runs on GitHub by itself.
- **GitHub Actions:** only when started by hand, under **Actions → Build IPA and APK → Run workflow**. On `testing` it updates the Android and Windows apps; with **Publish this build as a GitHub release** ticked it builds everything and publishes a release.
- **Locally:** `./build.sh` (iPhone), `./build-mac.sh` (Mac; `--install` puts it in Applications) and `./build-tv.sh` (Apple TV) need macOS with Xcode 27.1+. Android: `gradle assembleRelease` in `android/`.
- **Tests:** `./Tests/run.sh` (any host Swift toolchain; on a Mac it checks the watch's video files too). `publish.sh` runs it for you.

## Notes

- The ad-free servers are run by volunteers. They see which channel you open and your IP address, never your Twitch login, and the video itself always comes from Twitch.
- Not affiliated with Twitch. Ad handling draws on [TwitchAdSolutions](https://github.com/ryanbr/TwitchAdSolutions) and [streamlink](https://github.com/streamlink/streamlink). GraphQL shapes follow [Xtra](https://github.com/crackededed/Xtra).
