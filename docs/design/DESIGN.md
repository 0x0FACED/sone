# Design direction — editorial desktop music library

## Intent
Calm, precise, music-first. Spotify's density and navigation, Apple Music's artwork hierarchy, and the restraint of native desktop apps. Do not clone branding or exact layouts. This is a personal collection, not a streaming storefront. Default to dark theme for the initial design; light theme may follow.

## Layout
Wide desktop: left navigation (216–248 logical px), flexible central library,
optional right Now Playing/Queue panel (288–320 px), persistent bottom playback
bar (76–88 px). The prototype pins Now Playing at 1200 px and above, moves it
to a drawer below 1200 px, and uses a navigation rail below 960 px. Below
640 px, use a phone library, bottom navigation, a mini-player and a separate
full-screen Now Playing route instead of desktop columns.
Place folder rescan beside the Sone wordmark in the desktop sidebar and
below the mark in the narrow rail, clear of the active page's controls.

## Visual system
Initial tokens (adjust after reviewing the reference screenshots): background #121316, surface #191B1F, elevated #22252A, border #303339, foreground #F2F3F5, muted #A2A6AF, accent #A8D5BA. Validate contrast, including text over accent. Use one restrained accent for active states, not every button. Artwork provides color. No gratuitous gradients, glassmorphism, giant hero text, pills everywhere or dashboard cards around every section.

Typography: native-feeling sans serif, 13–14 px primary desktop body, 12 px secondary, 22–28 px page titles; tabular numerals for durations. Spacing scale: 4/8/12/16/24/32. Corner radii: 6–10 px for surfaces, small on list artwork. Prefer whitespace and subtle dividers over nested borders. Use consistent outline icons; no emoji as UI icons.

Shared UI colors, typography, field and slider styles live in `lib/src/shell/design.dart`.
Reuse the surface, icon button, filter button and search field in
`lib/src/shell/components.dart`. Cover artwork keeps its own illustration
palette. Keep interface copy, including accessibility labels and tooltips,
in the RU/EN resource bundles, not in widgets.

The brand mark is the mint S tile: masters and platform files are documented
in `docs/brand/README.md`; the 34 px in-app version is `SoneMark` in
`lib/src/shell/components.dart` and must keep the same geometry.

## Library
Default view is a dense virtualized track list: artwork 36–44 px, title and artist, optional album/source, duration, context actions. Row height about 56 px. Show selected and playing states distinctly. Double-click or explicit play action starts playback; single-click selects. Context menu includes Play next, Add to queue, Favorite, Add to playlist and Open in Telegram where supported. The library header contains the local filter; it does not open a separate search destination. Show clear empty, indexing, offline and error states.

While indexing, rotate the refresh icon and fade in a short live status in
the heading row. Reserve that space so the filter and tracks don't move.
Reduced motion keeps the icon static and switches the status immediately.

## Player
Bottom bar: artwork/title/artist left; previous, play/pause, next, shuffle/repeat and a narrower centered seek block (about 38% of the bar width); speed, equalizer/sleep/lyrics, queue and volume right. Phone Now Playing keeps the bottom cards (sleep timer, equalizer, speed and queue) pinned at the bottom on both Cover and Lyrics, with compact top padding for the header, tabs and track block. Support 0.5×–2× in 0.25× steps and persist the chosen speed. Seek preview and keyboard controls; no position jumps from stale updates. Right panel shows artwork and queue; allow queue reorder and removal. Use meaningful buffering/download status rather than pretending audio is playing.

The mini and full player keep artist text visible while preparing audio;
the play control communicates loading. Long titles and artist names use the
same single-line scroll and fade reset. Player covers crossfade inside a
fixed square; reduced motion uses static labels and an immediate cover swap.
Phone Cover and Lyrics rotate as fixed-size faces. Animate the space above
the transport controls without resizing the karaoke viewport during a turn.
Ease the mini-player up from rest, without a fade, in both the library and
detail sheets.
On phones, album and artist detail sheets slide below the stationary wordmark
and dismiss with the same downward gesture as playlists.
On narrow screens the mini-player follows a downward drag. Dismissing it
stops playback and hides the card without clearing the queue. Clip the
translated chrome to the safe area so no part reaches the system gesture
inset. When the keyboard opens, the bottom chrome slides and fades from a
fixed safe-area anchor; only the scroll viewport follows the keyboard.
Reduced motion applies the same visibility and layout changes immediately.

## Interaction
Hover/focus/pressed/disabled/selected states; keyboard tab order and shortcuts that do not intercept text inputs. Visible focus, tooltips for icon-only actions, screen-reader labels, reduced-motion support. Use short subtle transitions, no layout shifts during artwork loading. Persist relevant UI preferences.

Local library transfer lives in Settings. The desktop dialog shows a QR
with a quiet border; Android shows a camera preview and asks for explicit
confirmation before sending. Keep progress and errors in the same dialog.

## Visual verification
First implement a visual prototype backed by deterministic fixture data, separate from release integrations. Include realistic long titles, missing artwork, duplicate tracks and large lists. Review screenshots at 1440x900, 1280x720, 1024x768 and 800x600 logical pixels. Check clipping, density, alignment, keyboard and loading/error states. Compare against approved references, not just whether the app compiles. Do not add more screens until the core shell and player are approved.

The prototype was inspected at all four desktop viewport sizes and at
390×844 for the phone library and full-screen player. The Linux GTK app
was launched and captured natively; the phone review used Chromium touch
emulation, not an Android device. Desktop keyboard search and row activation,
queue drag and Next, and phone mini-player navigation and queue removal were
exercised. The Android ARM64 debug APK builds. Approve the shell before
wiring Telegram and real playback.

## References
See the [reference board](references/README.md). The supplied desktop concept
sets the approximate panel proportions and artwork hierarchy, not an exact
copy target. Review phone and desktop together; no Spotify branding or artwork
is shipped as app content.
