# Product brief

## Goal
A native-feeling music player for listening to audio stored in Telegram chats, bots, channels and Saved Messages. Telegram is a source, not the user interface. No mandatory custom server or separate upload workflow.

## Initial target
Linux desktop first (including Wayland). Desktop keyboard and mouse interactions are first-class. Android also plays local music and can send its library to Linux. Telegram integration is Linux-only.

## Primary journey
1. Sign in to a Telegram user account.
2. Select one or more chats containing music (including private bot conversations).
3. Index audio history incrementally, show progress and permit browsing before full sync completes.
4. Search and play a track; navigate the queue, seek, pause, shuffle and repeat.
5. Automatically discover new audio while connected; retain local library metadata across restarts.
6. Control playback with system media keys and MPRIS/playerctl.

## MVP
- Authentication including applicable Telegram 2FA and recoverable errors.
- Source management and incremental, resumable synchronization.
- Tracks list with artwork, title, artist, duration, source and date where available; inline local search by title, artist and album, and sorting.
- Persistent queue, favorites and local playlists; previous/next, volume, seek, playback speed (0.5×–2× in 0.25× steps), shuffle, repeat, optional crossfade (1–6 s), adaptive equalizer (5 bands on narrow screens, 10 bands on wide screens with built-in and custom presets), and synchronized/plain lyrics (local `.lrc` sidecars and configurable LRCLIB lookup with karaoke auto-scroll and tap-to-seek).
- On-demand download, bounded disk cache, prefetch upcoming tracks, cancellation and error/retry UX.
- Linux media integration; settings, sign out and clear local data.
- Explicit manual LAN transfer between Android, Linux, Windows and macOS (both send and receive on every supported device) via a temporary QR code or copyable pairing code. Preserve receiver-only media; replace metadata, custom art and favorites on exact matches, and update previously imported playlists in place.

## Not MVP
True streaming by byte range, gapless, Last.fm, continuous or automatic background cross-device sync and other music sources. No music download scraping, recommendation service or social feed. (Opt-in/configurable cover art and lyrics lookups from open music catalogs are cached locally on disk.)

## Discovery and import
Keep external discovery separate from the local library filter. On desktop platforms, the Search tab supports querying YouTube and SoundCloud (or pasting direct links) through a user-installed `yt-dlp` binary, previewing audio from a temporary cache, and explicitly downloading tracks (`m4a`/`opus`) into the local library. On Android the Search tab uses an embedded Dart YouTube client for YouTube search, preview and audio-only downloads; external `yt-dlp` binaries remain desktop-only.

## Quality
Fast startup from local metadata; playback not blocked by indexing; understandable offline/loading/error states; large libraries use virtualized lists. Never claim missing metadata or artwork as known. No fake playback or fabricated catalog in release builds.
