# Speaker Sync

Plays everything on your Mac through two speakers of any make at once, with separate
delay, volume, bass, treble and channel settings for each. Needs macOS 14.4 or later.

## Install

1. Download `Speaker-Sync-1.0.0.zip` from [Releases](https://github.com/aaf091/bt-speaker-sync/releases/latest)
   and open it, then move **Speaker Sync** to your Applications folder.
2. Open it. macOS will block it the first time, because the app is not notarized by Apple.
   Go to System Settings → Privacy & Security, scroll down and click **Open Anyway**.

If you would rather not do that, build it yourself (see below).

## Use

1. Connect both speakers in System Settings → Bluetooth.
2. Open Speaker Sync and press **Start**. Allow audio recording if macOS asks.
3. Put the Mac where you listen and press **Auto-sync**. It plays chirps through each speaker,
   times them with the Mac's built-in microphone and sets the delays, then balances the
   volumes so Speaker 1 leads and Speaker 2 fills in. Run it again after each Start, because Bluetooth timing changes every time.
4. To adjust by ear instead, turn on **Sync click**. If you hear two clicks, add delay to the speaker that clicks
   first until they merge. Turn it off again.

While playing, both speakers share one Mac volume, so the volume keys and the speakers' own
buttons move both. Use the sliders in the app to change the balance between them. Settings are
remembered for each speaker. Quit the app to return the Mac's sound to normal.

## Build

Needs Xcode.

- `./build.sh` builds `build/Speaker Sync.app`.
- `./release.sh` builds the zip for a release.
- `env -u SDKROOT xcrun --sdk macosx swift test` runs the tests.

## Privacy

The app makes no network connections and collects nothing. Captured sound and Auto-sync's
microphone recording stay in memory and are discarded. The repository's daily usage check only
reads GitHub's public counts of downloads, stars and forks.

## License

[MIT](LICENSE)
