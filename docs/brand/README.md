# Sone brand mark

Direction A, **Level S**, approved 2026-11-29. The name's S, built from the
same round-capped bar geometry as the player's controls.

## Palette

| Token | Hex | Use |
|---|---|---|
| accent | `#AAD8BE` | icon tile, in-app mark |
| onAccent | `#192A22` | S on the tile |
| background | `#131417` | dark variant tile |
| foreground | `#F1F2F3` | light test surface |

## Geometry

Master canvas 256 × 256. Tile `rect rx="56"` (21.9 %). The S is one filled
outline, 188 × 188, optically centred (34 px margins): three horizontal runs
(36 thick) joined by two half-turns (38 radius, 20 inner radius) and two round
caps (18 radius). The path is shared with `SoneMark` in
`lib/src/shell/components.dart`; keep both in sync.

## Files

| File | Use |
|---|---|
| `sone-app-icon.svg` | primary icon: rounded tile, transparent corners (Linux, web, Windows, sidebar) |
| `sone-app-icon-square.svg` | full-bleed square for iOS, which applies its own mask |
| `sone-app-icon-maskable.svg` | full-bleed, S at 60 % for Android/Web maskable safe zone |
| `sone-app-icon-macos.svg` | macOS grid: tile inset 20/256 |
| `sone-app-icon-dark.svg` | dark tile + mint S, for dark surfaces |
| `sone-mark-{ink,black,white}.svg` | symbol only, one colour, transparent |
| `gallery.html` | size/background comparison used for approval |
| `concepts/` | the three approved-round concepts; A is the source of truth |

Rasters are committed next to their consumers:

- Linux: `linux/packaging/icons/hicolor/<size>/apps/dev.sone.sone.png`, a `scalable/apps` SVG, and `linux/packaging/dev.sone.sone.desktop`
- Android: `mipmap-anydpi-v26/ic_launcher.xml` (adaptive: `values/ic_launcher_background.xml`, `drawable/ic_launcher_foreground.xml`, `drawable/ic_launcher_monochrome.xml`; S at 65 % for the 66 dp safe circle) plus `mipmap-*/ic_launcher.png` for API < 26
- iOS: `ios/Runner/Assets.xcassets/AppIcon.appiconset/`
- macOS: `macos/Runner/Assets.xcassets/AppIcon.appiconset/`
- Windows: `windows/runner/resources/app_icon.ico` (16–256)
- Web: `web/favicon.png`, `web/icons/Icon-{192,512}.png`, `web/icons/Icon-maskable-{192,512}.png`

Regenerate a raster with `rsvg-convert -w N -h N -o out.png <svg>`; generate
the Windows ICO with `render_png.py <svg> --ico <out.ico> --ico-sizes 16 24 32 48 64 128 256`.

## Usage

- Minimum size 16 px; the same drawing is used at every size (no small-size cut).
- Clear space: at least the cap radius (18/256 of the icon) on all sides.
- On the sage tile use ink `#192A22`; on ink use mint `#AAD8BE`. Do not add
  gradients, shadows or outlines.
- Install the Linux icon set under `/usr/share/icons/hicolor/` and the desktop
  file under `/usr/share/applications/`, then refresh the icon cache. The
  bundle alone does not register a launcher entry.

## Open items

- The Android adaptive icon was checked in the built APK resource table and
  rendered against circle/squircle masks, not on a physical device. Launchers
  can cache the old icon; reinstall or clear the launcher cache after updating.
- Trademark clearance and a reverse-image search were not performed; the mark
  is not guaranteed clear for registration.
