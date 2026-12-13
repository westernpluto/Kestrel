# Kestrel for Windows

The desktop app: browse, Following, search, channels, live streams and VODs with chat beside the
video, sign-in with a code (twitch.tv/activate), and the same ad handling as the phone apps.

- **Twitch, playlists, ads and chat** are the Android app's own code (`android/app/src/main/java/app/kestrel/{core,chat}`),
  compiled here as is; `src/main/kotlin/app/kestrel/core` has desktop versions of its three Android-only files.
- **Video** is libVLC: Kestrel serves its own playlists (ads taken out, low-latency segments added)
  from `127.0.0.1` and VLC plays them; each frame is drawn by Compose, so controls and chat sit over it.
- **UI** is Compose for Desktop.

CI (`build-windows` in `.github/workflows/build.yml`) builds `Kestrel-Windows.msi` and a portable zip
with VLC 3.0.21 packed inside.

From source (with VLC installed): `gradle run`. A quick playback check from the command line:
`gradle probe --args="<channel>"`.
