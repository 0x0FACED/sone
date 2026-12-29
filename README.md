<p align="center">
  <img src="linux/packaging/icons/hicolor/128x128/apps/dev.sone.sone.png" width="76" height="76" alt="Sone logo">
</p>

<h1 align="center">Sone</h1>

**A local-first music player for your own collection.** Play files from your
device, keep playlists, favorites, lyrics and cover art in one place, sync your
library with other devices over your local network, and—on Linux—play music
from Telegram. Local files need no account and play offline.

[Install](#installation) · [Features](#features) · [Screenshots](#screenshots) · [Sync between devices](#sync-between-devices) · [Changelog](CHANGELOG.md)

> [!WARNING]
> **Personal project, provided as is.** Sone is a non-commercial app written for
> its author's own library, not a streaming service. It ships no music catalog
> and has no recommendation feed or social features.
>
> - It plays audio files that are already on your device.
> - On Linux it indexes audio that is already available in your own Telegram
>   account — Saved Messages or chats you belong to — using your own API
>   credentials.
> - On desktop, the optional **Search** tab can query YouTube and SoundCloud and
>   download selected tracks through a separately installed `yt-dlp` tool. Sone
>   does not bundle `yt-dlp` or provide access to content you are not allowed to
>   use; follow the terms of the services you use and the copyright law of your
>   country. Do not use Sone to redistribute other people's content.
> - Not affiliated with, endorsed by, or supported by Telegram, YouTube,
>   SoundCloud, Spotify, Apple or any music label.
> - No warranty of any kind. Back up your files; the author is not liable for
>   data loss or account restrictions. Telegram content that is secret,
>   protected or set to expire is not indexed.

## Screenshots

**Desktop** — library, current artwork, queue and synced lyrics in one window.

![Sone on Linux: track list, current artwork and the playback queue](docs/screenshots/linux-library.webp)

![Sone on Linux: synced lyrics panel next to the library and player](docs/screenshots/linux-lyrics.webp)

**Android** — library with mini player, cover/lyrics switcher and sleep timer.

<p>
  <img src="docs/screenshots/android-library.webp" width="230" alt="Sone library on Android: tracks and floating mini player">
  <img src="docs/screenshots/android-player.webp" width="230" alt="Sone playback screen on Android: artwork, seek bar and Cover/Lyrics tabs">
  <img src="docs/screenshots/android-sleep-timer.webp" width="230" alt="Sone sleep timer on Android: hours and minutes with five-minute step buttons">
</p>

*The built-in demo collection, available through the opt-in demo mode.*

## Features

- **Library and search.** Add music folders, browse tracks, albums, artists and
  playlists, and filter your library by title, artist or album. Favorites and
  user playlists are stored locally. On a computer `Ctrl+F` (on macOS `Cmd+F`)
  focuses the library search field.
- **Edit local metadata.** Change a local track's title, artist and cover art
  without rewriting the source audio file. Original tags stay intact on disk.
- **Playback and queue.** Play next, reorder or remove queue entries, seek,
  shuffle, repeat, and change playback speed from 0.5× to 2× in 0.25× steps
  from the desktop transport bar or the phone player. Shuffle and repeat start
  off. Sone remembers both modes and playback speed on this device.
- **Crossfade and equalizer.** Optional 1–6 second crossfade between tracks and
  an adaptive equalizer: 5 bands on phones and 10 bands on desktop, with a
  preamp, built-in presets and your own saved presets.
- **Sleep timer.** Open the sleep timer from the player. Set hours and minutes
  directly or adjust them in 5-minute steps; 0 h 0 m is rejected. You can stop
  after a countdown (with a badge on the phone player) or after the current
  track, which stops cleanly before repeat, auto-advance or crossfade.
- **Lyrics and karaoke.** Sone prefers a local `.lrc` sidecar next to the track,
  then its SQLite cache, then optional LRCLIB lookup
  (**Settings → Playback → Fetch lyrics automatically**). Plain and timestamped
  lyrics are supported, with active-line highlighting, automatic scrolling, tap
  on a line to seek and a button to return to the current line. On a phone,
  switch between Cover and Lyrics with the tabs or by swiping the 3D cube; on
  desktop the right panel offers Queue and Lyrics tabs.
- **Cover artwork.** Embedded artwork is cached at list and full-screen sizes
  without changing layout while loading. If a file has no embedded artwork, Sone
  can look it up in open music catalogs; this can be turned off in Settings.
- **Duplicates and hidden files.** Sone finds exact duplicate copies and
  probable duplicate tracks, and lets you review hidden duplicates and tracks
  removed from the library in
  **Settings → Local folders → Hidden & removed files**. From there you can
  restore entries or explicitly delete files from disk after confirmation.
  Physical deletion verifies the file still matches what was hidden; removing a
  track from the library only hides it from the catalog.
- **Appearance.** Choose an accent color from presets or match the playing
  track's cover art, and enable an optional blurred ambient cover background on
  the main screen, mini player and full player.
  On Linux, **Settings → Appearance → Hide window title bar** removes the
  header and its window buttons. Use your window manager shortcuts to move
  or close Sone. If the frame does not change immediately, restart Sone.
- **Desktop interface scaling.** Zoom the interface with `Ctrl +` / `Ctrl -` /
  `Ctrl 0` (using `Cmd` on macOS), or `Ctrl`/`Cmd` + mouse wheel. The chosen
  scale is persisted and shown in a small badge.
- **System integration.** Use the Android media notification and lock screen
  controls, or system media controls on Linux, macOS and Windows. On Linux Sone
  exposes MPRIS (including artwork URL and window raising, so `playerctl -p sone`
  and desktop media widgets work). Sone asks for audio focus on Android, ducks
  playback for short notification sounds, pauses briefly during transient focus
  loss and resumes when focus returns, pauses when another app takes focus or
  headphones are unplugged, and pauses on Linux when the active audio output
  disappears.
- **Audio ducking.** In **Settings → Playback**, choose how much of the
  current volume to keep during interruptions (0% mutes music, 100% disables
  ducking). The setting stays on this device. Android uses audio focus.
  Linux, Windows and macOS 14.2+ detect Telegram audio (including videos)
  and system sounds; unlabelled notifications may be missed.
- **Share tracks.** The track menu can open the Android system share sheet, copy
  the audio file to the desktop clipboard under a readable name, or send a local
  track directly to another Sone device on the local network.
- **Optional desktop search and downloads.** On Linux, macOS and Windows the
  **Search** tab can query YouTube and SoundCloud, or accept a pasted link,
  through a user-installed `yt-dlp` binary. On Android the same **Search** tab
  uses an embedded Dart YouTube client (no external binary) for YouTube search,
  preview and audio-only downloads. Preview streams use a temporary cache (up to
  six files, cleaned on start and exit) and do not pollute the library; an
  explicit download saves the native `m4a`/`opus` file to `Sone Downloads`,
  indexes it and writes clean `title`/`artist` tags when `ffmpeg` is available.
- **Network proxy.** Configure an optional SOCKS5 (`socks5h://`) or HTTP proxy;
  HTTP auth is supported and Settings can run a live connection test. The proxy
  applies to cover/lyrics lookups, external search and update checks.
- **English and Russian interface.**

## Installation

### Quick install and update (Linux x64 & macOS)

```sh
curl -fsSL https://raw.githubusercontent.com/0x0FACED/sone/master/scripts/install.sh | bash
```

Re-run the same command to update an existing installation (existing libraries
and settings are preserved). You can also pass `--version vX.Y.Z` or
`--skip-checksum` for releases published before `SHA256SUMS`.

### Manual download

Open [Releases](../../releases) and pick a build from **Assets**:

| Platform | How to run |
| --- | --- |
| **Linux x64** | Extract `sone-vX.Y.Z-linux-x64.tar.gz` as a whole and run `sone`. Check the [system requirements](docs/DEVELOPMENT.md). |
| **Android 7.0+** | Open `sone-vX.Y.Z-android.apk` on the phone. Android may ask for permission to install from this source. |
| **Windows x64** | Extract `sone-vX.Y.Z-windows-x64.zip` and run `sone.exe`. Requires the [Visual C++ Redistributable x64](https://learn.microsoft.com/en-us/cpp/windows/latest-supported-vc-redist). |
| **macOS, Apple Silicon and Intel** | Extract `sone-vX.Y.Z-macos-universal.zip` and open `sone.app`. The build is not notarized, so macOS may block the first launch. It runs without App Sandbox so external `yt-dlp`/`ffmpeg` binaries work; existing sandbox-container data is migrated automatically on first launch. |

If **Releases** is empty, no build has been published yet. There are no iOS or
browser builds.

Sone checks for new public GitHub releases the first time you open Settings. On
Android you can download the APK in **Settings → About** and confirm the update
in the system installer. On desktop Sone opens the release page: download the
new archive and replace the app manually.

## Getting started

**Music from your device.** Open **Settings → Local folders**, add a music folder
and return to **My Music**. Use **Rescan folders** in the same settings section
or the refresh button at the top-right of the main screen to re-read folders.
On Android grant audio access on first launch: the app picks up the default
`Music` and `Download` folders when they exist. Tap a track on the phone to start
listening; double-click on a computer.

On a narrow screen, swipe down on the mini player to stop and hide it without
clearing the queue; start playback again to bring it back. Open an album, artist
or playlist sheet and swipe down to return to the collection.

Sone reads titles and artists from MP3, FLAC, Ogg Vorbis, Opus, M4A, AAC and WAV
tags when present. If tags are incomplete, it can use an `Artist - Title`
filename. It does not show a guessed artist for a plain filename.

Long-press a local track to select others. **Remove from library** keeps the
files on disk: **Rescan folders** brings them back. **Delete from device**
removes the files themselves after confirmation, if the system allows it. Android
may show an additional system confirmation. Hidden duplicates and catalog
removals can be reviewed later in
**Settings → Local folders → Hidden & removed files**; only explicit deletion
removes a file from disk.

## Sync between devices

The **Settings → Sync & transfer** sheet combines continuous LAN sync, one-shot
QR library transfer and direct single-track sends. All of them stay on your
local network; Sone has no relay server or cloud account.

### Continuous LAN sync

Local sync starts off. Turn it on to start it automatically whenever Sone
opens. Scanning or sending a track can start it for the current session
without changing that preference.

1. Connect both devices to the same Wi-Fi/LAN and open Sone on each.
2. Open **Settings → Sync & transfer**. Under **Local sync**, give the device a
   recognizable name if you like, then tap **Scan**. If UDP discovery is blocked,
   use **Add by IP** with the address and port shown on the other device.
3. Pair the devices. Both must confirm the same 6-digit code. After pairing,
   keep **Sync with this device** enabled for each device you want to sync.
4. **Sync now** exchanges pending changes immediately; **Send missing audio**
   pushes all missing local files and custom covers (use it for initial catch-up
   or after re-pairing). New local files and cover changes are sent automatically
   to paired online peers as targeted updates, including downloads imported from
   `yt-dlp`.

Update both devices to sync manual cover replacements and removals.
The latest cover edit wins independently of title and artist changes.
Images fetched from online catalogs stay in each device's own cache.

Sone syncs track metadata edits, favorites, playlists and their members, track
deletions/restores, audio files and custom covers. Tracks are matched by content
signature, so a renamed copy on another device is still recognized. Concurrent
changes converge deterministically: the newer edit wins, with deletions
replicated as versioned tombstones so an offline or older device cannot quietly
resurrect a removed track. Sync sessions are authenticated and encrypted with
keys established during pairing.

If an old transfer appears as `sone-transfer-…` with no artist, update both
devices to **2.1.2** or later and open Sone on the same LAN with sync enabled.
The affected device asks its paired peers for matching titles and artists
without downloading the songs again. You can also use **Sync now** on the
affected device. No need to delete tracks or pair again. If no peer has the
original metadata, use **Edit metadata**; explicit edits take precedence.

Android background limits prevent always-on sockets there; continuous sync runs
while Sone is open and catches up when the app returns to the foreground.

### Send a single track

Open the track menu for a local track, choose **Send to device**, and pick a
nearby Sone device. The receiver gets an accept/decline prompt. Accepted files
are saved under **Transferred music** and added to the library.

### One-shot QR transfer

Open **Settings → Sync & transfer → Receive library** on the receiving device
to show a temporary QR code and copyable transfer code. On the sending device
open **Send library**, scan the QR code on Android or paste/type the code, then
confirm. Every supported desktop and Android build can send and receive.

The QR code is a temporary pairing secret, not a copy of the library. Don't
share it. Audio and library data travel directly over an encrypted connection.
Sone updates tracks that match by file contents, even if filenames differ, and
leaves receiver-only tracks and playlists in place. Edits made *in Sone* don't
change the audio file, so they still match. If the file itself changed, the new
version is imported separately.

New audio appears under **Transferred music**, in `transferred_music/` next to
the local database: `~/.local/share/sone/` on Linux, `%LOCALAPPDATA%\sone\` on
Windows, and `~/Library/Application Support/sone/` on macOS. Manage it from the
library like other tracks. Transfer includes title and
artist edits, custom covers, playlists and local favorites. A nonempty local
playback queue is restored paused for the current session. Telegram sessions and
credentials, device settings, and files outside the indexed local library aren't
transferred.

Android decodes QR images on-device using bundled ML Kit. No Internet connection
is required for a LAN transfer. See [Google's ML Kit terms and metrics disclosure](https://developers.google.com/ml-kit/terms).

## Music from Telegram

**Linux only.** To add music from Telegram Saved Messages or another chat:

1. Get your own API ID and API hash from **API development tools** on
   [my.telegram.org](https://my.telegram.org).
2. Open **Settings → Telegram → Connect Telegram**. Sone asks for the API ID and
   hash unless they are already stored in the system keyring. Enter your phone
   number: Sone tells you where the code is delivered. If Telegram permits a
   resend, **Send code again** becomes available after a countdown. If Telegram
   asks for a two-step verification password, enter it in Sone.
3. Press **Choose Telegram chat** and pick one chat. Tracks appear as the scan
   progresses. The first playback downloads the whole track.

If you mistyped the number before signing in, press **Another number** on the
code screen. If you are already signed in, choose
**Settings → Telegram → Sign out of Telegram** and connect another account. API
credentials and your local library are preserved; Telegram downloads may be
removed. To explicitly replace `api_id` and `api_hash`, press
**Change API data** in Settings or in the sign-in form.

Sone does not search all of Telegram; it indexes only the chat you select.
Telegram is not a substitute for the desktop **Search** tab, which separately
uses a user-installed `yt-dlp` for YouTube and SoundCloud when available.

---

[For developers: building, diagnostics and releases](docs/DEVELOPMENT.md)
