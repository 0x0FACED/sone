# Architecture

## Product stack proposal
Flutter/Dart; Riverpod for state; SQLite/Drift for local metadata and FTS where available; TDLib via a maintained binding or a small FFI adapter; media_kit/libmpv as initial audio engine candidate; Linux MPRIS integration via a compatible adapter. Verify native dependencies, packaging, licensing and API compatibility before locking choices.

## Boundaries
- `app`: bootstrap, routing, theme, lifecycle.
- `features/auth`, `features/sources`, `features/library`, `features/playback`, `features/playlists`, `features/settings`: UI and application logic.
- `integrations/telegram`: TDLib request correlation, update dispatch, authorization, history pagination and file downloads.
- `integrations/audio`: playback engine and state mapping.
- `integrations/platform`: system media session and platform capabilities.
- `data`: SQLite schema, migrations, queries and file cache.
- `shared`: genuinely shared domain types and UI primitives.

Avoid creating empty layers just to satisfy this outline. Dependency direction: UI -> application contracts -> adapters. No reverse dependency on widgets.

## Data and concurrency
Use account + chat ID + message ID as source identity; do not assume Telegram file IDs are durable global identifiers. Track metadata and local file cache are separate. Upsert idempotently; reconcile deletions and edits where supported. Persist sync cursors per source; paginate and back off on API throttling. Do not block UI on history sync. Keep one TDLib update receiver and correlate requests using unique request IDs. Design account switching and sign-out to cancel work and isolate data.

Playback owns queue, current track, repeat/shuffle, position and transport state. Guard against stale downloads on rapid track changes. A cache entry in use must not be evicted. Initial playback strategy: complete download, then play locally; prefetch next tracks under bounded concurrency. Offline playback only for available cached files. True range streaming is deferred.

Shuffle and repeat (`off`, `all`, `one`) default to off. The shell restores
them from `local_meta` before queue setup and persists changes from the shared
playback controller, including system media commands. These preferences and
the existing `network_proxy` setting stay on the device.

Playback speed is normalized to 0.5×–2× in 0.25× steps and persisted in
`local_meta`. The active media engine applies the rate to the active slot and
any prepared or crossfading slot; MPRIS exposes it as `Rate` within the same
bounds, and Android media state carries it as the playback speed while audible.

The controller opens one file at a time by default. Disable libmpv's `gapless-audio`
for this model: the native EOF event must wait for the output buffer to
drain before the controller stops or opens another file. Neither catalog
duration nor the last position update is a completion signal. When optional crossfade is enabled (1–6 s), `MediaKitAudioEngine` lazily allocates
a second `NativePlayer` slot to pre-open the next ready track and applies an
equal-power (`sin`/`cos`) ramp while keeping `userVolume` separate and unloading
the fading slot as soon as the transition completes. Live 10-band equalization
is applied across active slots via `format=floatp` and throttled per-band
labeled `libmpv` `lavfi` `equalizer` filters (`af-command ... equalizer`),
bypassed cleanly when disabled. Preamp and crossfade gain use `libmpv`'s
`volume-gain` when available (`mpv >= 0.39.0`) and fall back to cubic `volume`
scaling on older prebuilt `libmpv` binaries.

## First spike acceptance
On Linux: authorize a real account using locally supplied Telegram API credentials, select one chat, index audio, download and play a track, seek/pause/resume, switch tracks, verify MPRIS via `playerctl`. Restart and verify local catalog/session persistence. Document packaging constraints, credentials handling and any unresolved risks. Use local fixtures for automated tests; never require real credentials in CI.

## Linux spike decisions

The explicit `lib/linux_spike.dart` entrypoint composes Telegram, a small
SQLite catalog, one playback controller, and MPRIS. It can run via `dart run`
or as a Flutter GTK target. Riverpod and Drift remain options for the
product; this slice does not need application-wide state wiring, schema
generation, or FTS.

| Component | Selected dependency and constraint | Packaging and license |
| --- | --- | --- |
| Telegram | [`tdlib` 1.8.70](https://pub.dev/packages/tdlib/versions/1.8.70), pinned to [native schema `c8828d50`](https://github.com/tdlib/td/tree/c8828d50f5eac2fc7089ce1089d7ce9095c61b5e). Flutter ≥3.38.0; app Dart constraint `^3.10.4`. | BSD-3-Clause binding; TDLib Boost-1.0. The [package hook](https://github.com/i-Naji/tdlib/blob/master/hook/tdjson_sources.json) verifies a pinned SHA-512 digest of [Linux x64/glibc prebuilt `0.1008070.0`](https://registry.npmjs.org/@prebuilt-tdlib/linux-x64-glibc/0.1008070.0). No custom FFI or native compile step in this checkout. |
| Audio | [`media_kit` 1.2.6](https://pub.dev/packages/media_kit/versions/1.2.6) (Dart ≥3.1 <4), system `libmpv.so.2`. Validated with Arch mpv `1:0.42.0-2`. | MIT binding. The [Linux helper plugin](https://github.com/media-kit/media-kit/blob/main/libs/linux/media_kit_libs_linux/linux/CMakeLists.txt) does not bundle libmpv; the audio-only slice uses the binding directly. No libmpv/FFmpeg binaries in the Sone bundle. Upstream [mpv](https://github.com/mpv-player/mpv/blob/master/Copyright) is GPL-2.0-or-later by default; `-Dgpl=false` excludes its GPL-only code, but the linked [FFmpeg](https://ffmpeg.org/legal.html) and other dependencies can still change the effective terms. |
| Catalog | [`sqlite3` 2.9.4](https://pub.dev/packages/sqlite3/versions/2.9.4), system `libsqlite3.so`; UPSERT needs SQLite ≥3.24.0. | MIT binding, [SQLite public domain](https://sqlite.org/copyright.html). No bundled SQLite binary. |
| Platform | Sone exports [MPRIS 2.2](https://specifications.freedesktop.org/mpris/latest/) root and player interfaces through [`dbus` 0.8.1](https://pub.dev/packages/dbus/versions/0.8.1) (Dart ≥3.0 <4). `secret-tool` from libsecret accesses the local keyring. | `dbus` MPL-2.0: make the covered source available and retain notices when distributing executables. System libsecret is LGPL-2.1-or-later and is not bundled. A generic audio-service plugin would add a second playback abstraction that the spike does not need. |

`flutter build linux --release --target lib/linux_spike.dart` produces
the terminal slice in `build/linux/x64/release/bundle/`.
Keep its binary, `lib/` and `data/` together per the
[Flutter Linux packaging guide](https://docs.flutter.dev/platform-integration/linux/building).
The TDLib code asset is bundled (about 60 MiB on x64); the prebuilt links
[OpenSSL, zlib and libstdc++ statically](https://github.com/eilvelia/tdl/tree/main/packages/prebuilt-tdlib).
The Arch-built launcher references `GLIBC_2.34`; this is not a portable
distribution baseline. Inspect both launcher and bundled libraries with
`ldd` and check dynamically loaded libraries with the actual launch paths.
For a curated build, the wrapper supports `hooks.user_defines.tdlib.library_path`
with a locally built, matching TDLib. Use a clean target-distro image for
release testing rather than assuming the development bundle is portable.

### Evidence

- Arch x86-64/Wayland, Flutter 3.38.5 / Dart 3.10.4: formatting, analysis,
  26 deterministic Flutter tests, and a Linux release build passed.
- The packaged `--check-tdlib` loaded TDLib 1.8.70. A separate native
  client emitted `authorizationStateWaitTdlibParameters` and closed
  without submitting credentials. This is not end-to-end Telegram auth.
- The release binary played local MP3/FLAC with libmpv. Captured non-silent
  PCM at an isolated PipeWire sink. `playerctl` exercised metadata, pause,
  absolute and relative seek, resume, next/previous and stop; the MPRIS
  name disappeared after exit.
  The smoke run used a local extraction of the signed Arch mpv package,
  not a system-wide installation.
- An isolated Secret Service verified hidden terminal input, key retention
  after `--configure`, TTY echo restoration on SIGINT, and a competing
  profile lock. Catalog selection and track metadata survived a SQLite
  close/reopen in tests. Telegram session reuse is not yet verified.

### Risk register

| Risk | Current mitigation and remaining decision |
| --- | --- |
| Login and Telegram API behavior | Test the [real-account walkthrough](DEVELOPMENT.md#проверка-на-реальном-аккаунте), including permitted media in Saved Messages and restart. Verify the live login states and rate limits. Phone/code/2FA and email are implemented; QR, registration, and purchase-required flows are out of scope. |
| Growing catalog and file cache | Only explicitly selected audio is downloaded. Files must finish downloading before playback, and stale requests cannot start an old track. Pages are upserted as received; `sync` scans from the beginning rather than resuming a persisted cursor. Before the product UI is connected, decide on cache bounds, reclamation, background sync, and deleted/changed metadata reconciliation. |
| Native binary origin, compatibility and licensing | Keep the exact TDLib schema pin and verified checksum. Choose a supported distro baseline and validate it in a clean image. Before redistribution, inventory the exact prebuilt's statically linked code and notices, and decide whether to depend on distro libmpv or ship audited LGPL-compatible builds with corresponding sources and notices. |
| Linux session assumptions | The credential store fails closed without working Secret Service. Validate additional desktop/keyring combinations and system media-key routing; `playerctl` on the session bus was exercised, hardware keys were not. |
| Telegram distribution policy | This is a local developer spike, not a release. Before publishing, review [Telegram API terms](https://core.telegram.org/api/terms), including sponsored messages if exposing channel content. Secret/protected sources and non-savable/expiring audio are not indexed. |

## Graphical Linux integration

The default Linux entrypoint opens the real `LinuxMusicSession`, the SQLite
catalog, and one `PlaybackController` used by both the Flutter shell and MPRIS.
The native audio engine initializes on first playback, so a missing libmpv
does not block sign-in or indexing. The GUI surfaces a playback failure;
unavailable system controls do not block the in-app player. A window close
requests asynchronous cleanup of the session, media service, and engine.

The Linux runner keeps the same GTK window and Flutter view when toggling
the title bar. `LinuxWindowController` persists `title_bar_hidden` in
`local_meta` (default false) and applies it through the desktop window
channel before the first frame and on changes. For external X11 decorations
GTK can request a live change but cannot confirm the window manager obeyed
it, so Settings also explains how to apply the choice on restart.

`MusicSession` is the UI-facing contract. The Linux implementation owns the
profile lock and keyring, typed auth prompts, Telegram client, and the selected
chat's cached catalog. It publishes saved pages while sync runs; changing the
source invalidates the previous sync, and a connection failure preserves
previously saved pages. The downloader resolves each message via its source
identity and hands off a complete local file. The shell observes playback
snapshots and has no independent real queue or playback clock.

The code prompt carries Telegram's delivery method and resend deadline, not
the phone number or verification code. Submitting and resending are serialized
through the same pending prompt. After a successful resend the adapter waits
for TDLib to publish the new authorization state.

Changing the phone number sends a new authorization request on the same TDLib
client, without reopening a database that may restore the old challenge.
API credentials may be replaced explicitly before signing in; this keeps the
profile encryption key. After sign-out, Sone waits for TDLib to report `Closed`
before releasing the profile. The next sign-in reuses the keyring entry, loads
only the signed-in account's catalog, and does not restore Telegram entries
from the previous playback queue.

Scope: one selected Telegram source, background scans from the start (no
resumable cursor), persistent local favorites and session-local Telegram
favorites. Playback history is the prefix of the current in-memory queue, not
a separate log. Queue edits, shuffle and repeat are shared with MPRIS; no
bounded cache or live change reconciliation yet. API credentials and the
encryption key reuse the diagnostic slice's private keyring entry and data directory.

`--dart-define=SONE_DEMO=true` opts into fixture data at compile time. It opens
neither Telegram nor libmpv. The local library and playback also run on
Android, Windows and macOS; the Telegram session remains Linux-only.

The [release workflow](DEVELOPMENT.md#ci-и-выпуск-релизов) targets these four
platforms and builds the default app, not the diagnostic entrypoint.

### Audio focus, output loss and media keys

Android uses [`audio_session`](https://pub.dev/packages/audio_session/versions/0.2.4)
for music audio focus and `AUDIO_BECOMING_NOISY`.
[`audio_service`](https://pub.dev/packages/audio_service/versions/0.18.19)
publishes the media session. Both packages are MIT. On Android 15+
a background media command publishes an intent to play as **buffering** with
speed zero and waits for the foreground service to acknowledge it before
requesting focus. Only a granted request can start the engine; paused
playback does not keep a foreground service active. `LOSS_TRANSIENT_CAN_DUCK`
lowers the engine volume without changing the user's volume setting,
`LOSS_TRANSIENT` pauses while keeping focus and resumes on `GAIN`, and hard
focus or output loss pauses the same controller without automatic resume.

On Linux, Sone observes the output carrying its mpv stream through `pactl`
events or a native `pw-dump` monitor. It pauses only when that output or its
active port disappears, not when another device disconnects or when the
stream moves between healthy outputs. MPRIS advertises the controller
state; the compositor or keyboard daemon chooses which player receives
global media keys.

Desktop ducking is advisory: `DesktopAudioFocus` sends duck/restore events to
the same controller without requesting exclusive access or changing the mixer.
`ducking_volume_percent` in device-local `local_meta` controls how much of
the current master volume is retained (0–100%, default 70% on desktop,
20% on Android). These are libmpv slider units, not linear amplitude.
Android requests duck callbacks instead of automatic attenuation so Sone
can apply the same preference. Changes during an interruption update the
engine immediately; the master volume and MPRIS stay unchanged.

On Linux the route monitor
checks for active, unmuted Telegram, event, notification or communication
streams on Sone's actual sink. Windows and macOS publish aggregate activity
over `dev.sone.sone/audio_ducking` only while playback holds focus:

- Windows Core Audio watches Telegram.exe and system-sounds sessions across
  render endpoints, using peak meters to distinguish silence from playback.
- macOS 14.2+ uses Core Audio process output state for Telegram and known
  system sound/notification services. Older versions play without ducking.

These are stream signals, not an Android-style focus grant: Telegram video
can also trigger ducking, a running silent stream may count on Linux/macOS,
and very short or unlabelled notifications can be missed. No audio capture
or message access is needed.

On macOS, the same MIT `audio_service` dependency exposes Now Playing and
receives commands from `MPRemoteCommandCenter`. It does not use Android's
foreground/focus handshake. On Windows, the runner uses
[`ISystemMediaTransportControlsInterop::GetForWindow`](https://learn.microsoft.com/en-us/windows/win32/api/systemmediatransportcontrolsinterop/nf-systemmediatransportcontrolsinterop-isystemmediatransportcontrolsinterop-getforwindow)
from the Windows SDK and forwards commands on the Flutter platform thread.
Both publish one session for the window's playback controller; neither
installs a global keyboard hook.

### GitHub release updates

The application-owned update controller checks once when Settings opens,
with a manual recheck action. It reads installed package metadata through
[`package_info_plus`](https://pub.dev/packages/package_info_plus/versions/8.3.1)
and uses [`url_launcher`](https://pub.dev/packages/url_launcher/versions/6.3.2)
for validated GitHub release links (both BSD-3-Clause). It compares stable
release tags; a build number alone does not make a new GitHub release.

Portable desktop bundles are replaced manually. On Android an explicit
download writes a bounded private partial file and verifies the GitHub
asset size and SHA-256 using [`crypto`](https://pub.dev/packages/crypto/versions/3.0.8)
(BSD-3-Clause). The native host checks the package, version and signer
before offering the verified APK to the system installer. The digest
checks transfer integrity against GitHub metadata; the installed signer
is the independent continuity check. There are no embedded GitHub credentials
or silent installs.

### Local catalog scans

Long-press selection can remove local catalog entries without touching the
files, metadata overrides, or playlist references. Startup scans preserve
those removals; an explicit rescan clears them and reindexes available files.
There is no permanent ignore list.

Deleting from the device is a separate confirmed action. Only indexed files
that still match their scan are candidates. On macOS the unsandboxed build uses
normal user folder permissions (including TCC prompts); on Android the app can
request system approval for MediaStore
audio it cannot delete directly. Successful deletion drops the catalog entry
without excluding a future file at the same path. An active scan cannot
reinsert a deleted entry.

The local scanner refreshes changed files by size or modification time and
re-reads older duration revisions without discarding user metadata. Duration
parsing uses the container signature before the filename extension, and MP3
timing uses complete MPEG audio frames rather than a first-frame bitrate. Ogg
Opus and Vorbis use granule positions from the audio stream's last page.

Local metadata reads ID3 in MP3 and tagged AAC, comments in FLAC and
Ogg/Vorbis/Opus, metadata atoms in M4A, and RIFF INFO or embedded ID3 in WAV.
Track artist wins over performer, album artist and author where those tags
exist. Missing fields fall back individually to the filename; a plain
filename does not supply an artist. A metadata revision re-reads older
records without changing duration revisions, user edits or removals.

Telegram uses the title and performer supplied by TDLib first. Indexing
can fill missing fields from an already downloaded file but does not
request media. The first playback download can fill missing artist, album
and duration, then update the saved catalog and the selected track. A
title supplied by the file in place of a filename fallback is picked up on
the next source scan.

### Local library transfer

Every supported platform (Android, Linux, Windows and macOS) offers both
**Receive library** and **Send library** under **Settings → Local network transfer**.
`LanReceiver` binds an ephemeral IPv4 port, accepts one authenticated peer and
stops listening once paired. The pairing payload (`sone-transfer:2:...`, shown
both as a QR code and as a copyable pairing code) carries private endpoints and
a random 256-bit secret; unclaimed codes expire after two minutes. Both peers prove
knowledge of the secret using HKDF-SHA-256 and HMAC-SHA-256 with fresh
challenges. Ordered ChaCha20-Poly1305 frames authenticate the data, completion
and acknowledgement; the receiver acknowledges only after catalog publication.
The transport and archive are independently versioned.

The archive is an explicit catalog snapshot, not a copied database or
an archive of arbitrary paths. In LAN transfer (`sone-transfer:2:`), the
sender excludes hidden duplicate tracks (remapping playlist, favorite and
queue references to the canonical visible track) and streams the manifest; the
receiver matches existing audio and custom covers by SHA-256 on disk, falls back
to audio content signature (`audio_sig`) when file tags differ on the same
audio, and requests only missing media and artwork indices before the sender
streams those blobs. SQLite remaps playlist, local favorite and playback
references to receiver paths, updates matching records, and retains
receiver-only records. Full SHA-256 and `audio_sig` matches reuse receiver files
without rewriting them or retransferring their bytes. New audio is staged and
verified before publication in `transferred_music/` next to the local database.
Telegram credentials, source state, device settings and caches stay local.
Queue order, selected track and seek position are session state; they never
start audio automatically on import.

All targets run the same Dart listener and sender. The macOS build intentionally
omits App Sandbox (`macos/Runner/*.entitlements`) so the user-installed
`yt-dlp`/`ffmpeg` binaries can execute and access their own caches; folder and
local-network usage strings are declared in `Info.plist`, and the first launch
of the unsandboxed build copies legacy container data from
`~/Library/Containers/dev.sone.sone/Data/Library/Application Support/sone/`.
The copy retains absolute paths in SQLite. On opening a migrated catalog,
a one-time transaction remaps registered transfers and dependent local
references, not the operation log or LWW history. It checks the source stat,
destination conflicts, regular files and matching bytes (bounded samples for
large active tracks, not a byte-for-byte guarantee). Unverified paths stay
under their original root. Neither file tree is deleted. Each managed root
scans only its own registered descendants; normal folder walks skip both.
For legacy nonce filenames, a matching audio signature allows scans and
restores to keep meaningful catalog tags instead of a filename fallback.
Windows lets the OS firewall prompt on the first bind. Android sending offers
both the camera QR scanner and manual pairing code entry; desktop sending opens
directly in pairing code entry.

Dependencies: [`cryptography` 2.9.0](https://pub.dev/packages/cryptography/versions/2.9.0)
(Apache-2.0) provides the cross-platform primitives. [`qr_flutter` 4.1.0](https://pub.dev/packages/qr_flutter/versions/4.1.0)
and [`qr` 3.0.3](https://pub.dev/packages/qr/versions/3.0.3) (both BSD-3-Clause)
render the pairing QR. [`mobile_scanner` 7.1.4](https://pub.dev/packages/mobile_scanner/versions/7.1.4)
(BSD-3-Clause) uses Android CameraX and bundled ML Kit for offline scan.
ML Kit is subject to [Google's terms and metrics disclosure](https://developers.google.com/ml-kit/terms).

### External search and downloads

Desktop platforms run the user-installed `yt-dlp` binary through
`YtDlpDiscoveryClient`. Android uses `youtube_explode_dart` 3.1.0
(BSD-3-Clause), a pure-Dart YouTube client, behind the same
`ExternalDiscoveryClient` contract; it explicitly selects a VISIONOS player
client because the package's default clients currently receive 403 for media
URLs. No Python runtime or yt-dlp binary is bundled, SoundCloud is hidden on
Android, and previews use the temporary cache while permanent audio-only
downloads go to the app-support `Sone Downloads` folder before
`importExternalTrack`. Trade-off: YouTube extractor changes can break the
Dart client and require updating the dependency or client profile.

### Local cover-art and lyrics enrichment

For tracks missing embedded ID3/FLAC/MP4 cover art, `RemoteArtworkStore`
cascades across key-free HTTP endpoints (iTunes Search, Deezer Search, and
MusicBrainz + Cover Art Archive) using `dart:io`'s `HttpClient` without extra
third-party packages, persists validated images in `artwork_cache/` indexed by
SQLite `remote_artwork_cache` with negative-cache TTL and cache-size bounds, and
is gated by the persisted `remote_artwork_enabled` preference in Settings.

For lyrics, `RemoteLyricsStore` checks adjacent `.lrc` sidecar files first,
then SQLite `remote_lyrics_cache` (7-day negative-cache TTL on misses, skipped
on transient network failures), and falls back to LRCLIB (`/api/get` then
duration/metadata-scored `/api/search`) via the shared `RemoteLookupHttp` client
when `remote_lyrics_enabled` is enabled in Settings. `LyricsView` drives karaoke
highlighting and auto-scroll directly from `ShellController.position` and seeks
via `ShellController.seek`.

### Continuous LAN sync (Stages 1–3 implemented)

The main Local sync switch persists `lan_sync_enabled` in `local_meta`
(default off). Only an explicit toggle changes startup intent. Scanning,
pairing and sending can start the service for the current session; stopping
the service at shutdown leaves the preference and per-peer choices intact.

Stage 1 (persistent `deviceId`, UDP broadcast discovery + direct-endpoint TCP
probing, one-time X25519 + 6-digit SAS pairing, persisted `sync_peer` records,
and Settings UI with per-device sync toggle) is implemented in
`lib/src/transfer/lan_sync.dart`, `lib/src/transfer/lan_sync_controller.dart`,
and `lib/src/shell/lan_sync_section.dart`. Stage 2 (`op_log`, contiguous
version vector, Lamport clock, deterministic LWW + tombstones, SQLite
persistence, live mutation emission, auto-sync on `vectorDigest` mismatch, and
authenticated ChaCha20-Poly1305 delta op exchange) is implemented in
`lib/src/transfer/lan_sync_oplog.dart`, `lib/src/transfer/lan_sync.dart`, and
`lib/src/local/local_library.dart`. Stage 3 (encrypted brokering of ephemeral
`sone-transfer:2:` sessions for delta media and custom-cover transfer) is
implemented in `lib/src/transfer/lan_sync.dart` and
`lib/src/transfer/lan_sync_controller.dart`, reusing
`exportLibraryDelta` / `importLibraryDelta`.

- **Discovery and trust:** Devices announce a minimal public payload over UDP
  broadcast (random persistent `deviceId`, display name, platform, sync TCP
  port, protocol version, a short version-vector digest, and a content-based
  media digest of visible audio signatures and custom covers). Because Android
  Wi-Fi stacks frequently drop or throttle UDP broadcasts, paired peers also
  persist their last known endpoint and probe it directly over TCP. Discovery
  alone never grants access: each peer pair completes a one-time pairing
  confirmation and stores a 256-bit shared `peerKey` to reuse the existing
  HKDF-SHA-256 / HMAC-SHA-256 / ChaCha20-Poly1305 session handshake from
  `lib/src/transfer/lan_transfer.dart`.
- **Loop-free, race-free replication:** Instead of blind event rebroadcasting,
  sync uses a per-device operation log (`op_log`) with immutable origin
  `(originDeviceId, seq)`, a Lamport timestamp `(lamportTs, originDeviceId)`,
  and a persisted version vector (`seen[deviceId] = maxSeq`):
  1. Applying a remote operation preserves its original `(originDeviceId, seq)`
     and does **not** increment the local `seq` or enqueue a re-emission.
  2. Any incoming operation with `seq <= seen[originDeviceId]` is ignored
     idempotently, preventing echo loops across 3+ peers (e.g. Linux → Mac /
     Android → Linux).
  3. Peers notify each other with a lightweight vector digest and pull only
     missing operations and missing content-addressed blobs (matched by
     SHA-256 and `audio_sig`).
- **Conflict resolution and deletions:** Metadata, favorites, and playlist
  state converge deterministically via Last-Write-Wins (LWW) ordered by
  `(lamportTs, originDeviceId)`. Deletions replicate as versioned tombstones so
  removed tracks or playlists cannot reappear from an older peer. Explicit
  rescans only restore catalog removals made on the local device; tombstones
  received from another peer stay hidden until explicitly restored. Audio files
  and custom covers are content-addressed and transferred via the existing
  two-phase delta exchange into a dedicated sync folder with atomic staging.
  Live changes are queued per peer in `sync_pending_media` and pushed as a
  targeted delta manifest containing only the new or changed track paths (and
  their covers), including `yt-dlp` imports. Pending paths survive restarts and
  are cleared per peer after acknowledgement; the manual audio-sync action
  still performs the full-library delta exchange for catch-up or a new peer.
- **Manual cover edits:** A `track_meta` operation on `art:sig:<audio_sig>`
  carries the winning SHA-256 digest or an empty string for an explicit clear.
  Its Lamport order is independent of the title/artist entity. Operations are
  acknowledged before sending custom images; commit checks the winning hash
  again so a delayed snapshot cannot undo a replacement or clear. Unversioned
  live snapshots can only fill empty artwork. Each new enqueue replaces the
  queue row; acknowledgements remove only the row IDs sent. Upgrading a paired
  library queues previously unversioned manual covers whose last text edit
  originated locally. Embedded artwork and online lookup caches are not edits.
- **LRC sidecar replication:** Adjacent `.lrc` sidecars (`<= 512 KB`) replicate
  as `track_meta` operations on `lrc:sig:<audio_sig>` carrying UTF-8 text and
  its SHA-256 digest. Peers materialize winning `.lrc` files atomically beside
  matching local tracks on commit/rescan/import, with LWW-state fallback in
  `resolveLyrics` when the local folder is read-only.
- **Portable tag baking on share:** `writeAudioTagsToFile` (`audio_tag_writer.dart`)
  embeds edited title, artist, album, and custom/stripped cover art into a
  staged MP3 (ID3v2.3), FLAC, Ogg Vorbis/Opus, or MP4/M4A copy during track
  sharing without modifying original library files or their `audio_sig`.
- **Legacy title recovery (2.1.2):** If a visible, registered track has its exact
  old `sone-transfer-<nonce>-<index>` basename as title, an empty artist and no
  override, discovery can trigger an exchange even with equal version vectors.
  Optional `metadataRequest` and `metadataReply` fields in the encrypted vector
  and ops frames carry up to 256 signatures and corresponding titles/artists.
  No new version, frames, file paths or operations are needed. Old peers ignore
  the optional fields; an incoming media delta can also repair the same fallback.
  After acknowledgement the client rechecks eligibility and only updates base
  metadata. Explicit edits and removals win. An unanswered signature does not
  trigger a new request on every announcement.
- **Platform caveats:** On Android, OS background limits prevent reliable
  always-on sockets without a foreground service; initial behavior targets live
  sync while Sone is open and automatic catch-up on resume.
- **Planned stages:**
  1. Persistent `deviceId`, UDP broadcast + direct-endpoint discovery UI in
     Settings, one-time pairing, and per-device sync toggle.
  2. Metadata, favorites, playlists, and tombstone replication via `op_log` and
     version vector, validated with deterministic 3-peer simulation tests
     (including echo suppression, concurrent edits, reordering, and restart).
  3. Background delta transfer for missing audio files and custom covers on top
     of `sone-transfer:2:`.
