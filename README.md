<p align="center">
  <img src="linux/packaging/icons/hicolor/128x128/apps/dev.sone.sone.png" width="76" height="76" alt="Sone logo">
</p>

<h1 align="center">Sone</h1>

**A music player for your own collection.** Play files stored on your device,
build your own playlists, and on Linux add music from Telegram. Local files need
no account and play offline.

[Install](#installation) · [Features](#features) · [Changelog](CHANGELOG.md)

> [!WARNING]
> **Personal project, provided as is.** Sone is a non-commercial app written for
> its author's own library, not a music service. It ships no music, has no
> catalog, search engine or downloader, and does not provide access to content
> you do not already have.
>
> - It plays audio files that are already on your disk.
> - On Linux it indexes audio that is already available in your own Telegram
>   account — Saved Messages or chats you belong to — using your own API
>   credentials. Nothing is fetched from third-party sites.
> - You are responsible for your own files, for following the
>   [Telegram API Terms of Service](https://core.telegram.org/api/terms) and for
>   the copyright law of your country. Do not use Sone to redistribute other
>   people's content.
> - Not affiliated with, endorsed by, or supported by Telegram, Spotify, Apple
>   or any music label.
> - No warranty of any kind. Back up your files; the author is not liable for
>   data loss or account restrictions. Telegram content that is secret,
>   protected or set to expire is not indexed.

## Screenshots

**Desktop** — library, player and queue in one window.

![Sone on Linux: track list, current artwork and the playback queue](docs/screenshots/linux-library.webp)

**Android** — library with a mini player, and a full-screen player.

<p>
  <img src="docs/screenshots/android-library.webp" width="260" alt="Sone library on Android: tracks and mini player">
  <img src="docs/screenshots/android-player.webp" width="260" alt="Sone playback screen on Android: artwork, seek bar and queue controls">
</p>

*The demo collection running on Linux and on an Android emulator.*

## Features

- **Organize your library.** Add music folders, browse albums and artists, and
  search the tracks you already added by title, artist or album. On a computer
  `Ctrl+F` (on macOS `Cmd+F`) focuses the search field.
- **Build playlists.** Save your own selections and favorite tracks. For local
  files you can change title, artist and cover art without rewriting the source
  file.
- **Control the queue.** Play a track next, reorder it, remove entries, and turn
  on shuffle and repeat. Use the Android media notification or the system
  media controls on Linux, macOS and Windows.
- **Review possible duplicates.** Choose which copies to keep. Sone does not
  delete the original files from disk unless you explicitly ask it to.
- **Find cover art.** If a file has no embedded artwork, Sone can look it up in
  open music catalogs. You can turn this off in Settings.
- **Stay in sync with the system.** Sone asks for audio focus on Android, pauses
  when another app takes it or headphones are unplugged, and pauses on Linux when
  the output it is playing to disappears.

The interface is available in English and Russian.

## Installation

### Quick install and update (Linux x64 & macOS)

```sh
curl -fsSL https://raw.githubusercontent.com/0x0FACED/sone/master/scripts/install.sh | bash
```

Re-run the same command to update an existing installation (existing libraries and settings are preserved). You can also pass `--version vX.Y.Z` or `--skip-checksum` for releases published before `SHA256SUMS`.

### Manual download

Open [Releases](../../releases) and pick a build from **Assets**:

| Platform | How to run |
| --- | --- |
| **Linux x64** | Extract `sone-vX.Y.Z-linux-x64.tar.gz` as a whole and run `sone`. Check the [system requirements](docs/DEVELOPMENT.md). |
| **Android 7.0+** | Open `sone-vX.Y.Z-android.apk` on the phone. Android may ask for permission to install from this source. |
| **Windows x64** | Extract `sone-vX.Y.Z-windows-x64.zip` and run `sone.exe`. Requires the [Visual C++ Redistributable x64](https://learn.microsoft.com/en-us/cpp/windows/latest-supported-vc-redist). |
| **macOS, Apple Silicon and Intel** | Extract `sone-vX.Y.Z-macos-universal.zip` and open `sone.app`. The build is not notarized, so macOS may block the first launch. |

If **Releases** is empty, no build has been published yet. There are no iOS or
browser builds.

Sone checks for new public GitHub releases the first time you open Settings. On
Android you can download the APK in **Settings → About** and confirm the update
in the system installer. On desktop Sone opens the release page: download the
new archive and replace the app manually.

## Getting started

**Music from your device.** Open **Settings → Local folders**, add a music
folder, and return to **My Music**. On Android grant audio access on first
launch: the app picks up the default `Music` and `Download` folders if they
exist. Tap a track on the phone to start listening; double-click on a computer.
On a narrow screen, swipe down on the mini player to stop and hide it without
clearing the queue. Start playback again to bring it back.
To re-read folders you already added, press the refresh icon next to the
**My Music** heading. On the phone, open an album, artist or playlist and swipe
down to return to the collection.

Sone reads titles and artists from MP3, FLAC, Ogg Vorbis, Opus, M4A, AAC and WAV
tags when present. If tags are incomplete, it can use an `Artist - Title`
filename. It does not show a guessed artist for a plain filename.

Long-press a local track to select others. **Remove from library** keeps the
files on disk: **Rescan folders** brings them back. **Delete from device**
removes the files themselves after confirmation, if the system allows it. Android
may show an additional system confirmation.

### Transfer a local library from your phone to a computer

1. Connect the phone and computer to the same local network.
2. In Sone on Linux, Windows or macOS, open
   **Settings → Local network transfer → Receive library**.
3. On Android, open **Settings → Local network transfer → Send library**,
   scan the code, and confirm.

Windows asks to allow incoming connections the first time; allow Sone on private
networks. macOS is sandboxed, so received files stay inside the app container.
Sending needs the Android camera scanner, so desktop builds only receive.

The QR code is a temporary pairing secret, not a copy of the library. Don't
share it. Audio and library data travel directly over an encrypted connection.
Sone updates tracks that match by file contents, even if the filenames differ,
and leaves computer-only tracks and playlists in place. Edits made *in Sone*
don't change the audio file, so they'll still match. If the file itself changed,
the new version is imported separately.

New audio appears under **Transferred music**, in `transferred_music/` next to
the local database: `~/.local/share/sone/` on Linux, `%LOCALAPPDATA%\sone\` on
Windows, and
`~/Library/Containers/dev.sone.sone/Data/Library/Application Support/sone/` on
macOS. Manage it from
the library like other tracks. The transfer includes title and artist edits,
custom covers, playlists and local favorites. A nonempty local playback queue
is restored paused for the current session. Telegram sessions and credentials,
device settings, and files outside the indexed local library aren't transferred.

Android decodes QR images on-device using bundled ML Kit. No Internet connection
is required for the transfer. See [Google's ML Kit terms and metrics disclosure](https://developers.google.com/ml-kit/terms).

### Music from Telegram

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

Sone does not search all of Telegram and does not import music from YouTube or
SoundCloud.

---

[For developers: building, diagnostics and releases](docs/DEVELOPMENT.md)
