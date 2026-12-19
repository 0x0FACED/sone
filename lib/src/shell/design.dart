import 'dart:math' as math;

import 'package:flutter/material.dart';

abstract final class SonePalette {
  static const background = Color(0xFF131417);
  static const field = Color(0xFF15171A);
  static const surface = Color(0xFF1B1D21);
  static const elevated = Color(0xFF24272C);
  static const border = Color(0xFF33373E);
  static const fieldBorder = Color(0xFF2B2E35);
  static const foreground = Color(0xFFF1F2F3);
  static const muted = Color(0xFFADB1B8);
  static const dim = Color(0xFF9499A2);
  static const accent = Color(0xFFAAD8BE);
  static const onAccent = Color(0xFF192A22);
  static const hover = Color(0xFF2A2D32);
  static const selected = Color(0xFF303935);
  static final focusOverlay = accent.withValues(alpha: 0.18);
  static final hoverRowFocus = accent.withValues(alpha: 0.16);
  static final artworkOverlay = background.withValues(alpha: 0.76);
  static final controlFocus = accent.withValues(alpha: 0.20);
  static final pressedRow = foreground.withValues(alpha: 0.08);
  static final cardBorder = border.withValues(alpha: 0.72);

  /// Active accent palette from the ambient theme, falling back to [accent].
  static SoneAccentPalette of(BuildContext context) =>
      Theme.of(context).extension<SoneAccentPalette>() ??
      SoneAccentPalette.standard;
}

/// Desktop UI zoom factor exposed to descendants that need to convert between
/// layout and window coordinates for overlay positioning.
final class SoneUiScale extends InheritedWidget {
  const SoneUiScale({required this.scale, required super.child, super.key});

  final double scale;

  static double of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SoneUiScale>()?.scale ?? 1.0;

  @override
  bool updateShouldNotify(SoneUiScale oldWidget) => scale != oldWidget.scale;
}

/// Keeps a [Slider] value indicator aligned under the desktop FittedBox zoom.
///
/// Flutter positions the indicator using `parentBox.localToGlobal(...)` against
/// `MediaQuery.size`, so the two must be in the same coordinate space.
final class SoneScaledSliderHost extends StatelessWidget {
  const SoneScaledSliderHost({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scale = SoneUiScale.of(context);
    if (scale == 1.0) return child;
    final media = MediaQuery.of(context);
    return MediaQuery(
      data: media.copyWith(size: media.size * scale),
      child: child,
    );
  }
}

/// Resolved accent tokens carried through [ThemeData.extensions].
@immutable
final class SoneAccentPalette extends ThemeExtension<SoneAccentPalette> {
  const SoneAccentPalette({
    required this.accent,
    required this.onAccent,
    required this.selected,
    required this.focusOverlay,
    required this.hoverRowFocus,
    required this.controlFocus,
  });

  static final standard = SoneAccentPalette(
    accent: SonePalette.accent,
    onAccent: SonePalette.onAccent,
    selected: SonePalette.selected,
    focusOverlay: SonePalette.focusOverlay,
    hoverRowFocus: SonePalette.hoverRowFocus,
    controlFocus: SonePalette.controlFocus,
  );

  factory SoneAccentPalette.fromAccent(Color accent) {
    if (accent.toARGB32() == SonePalette.accent.toARGB32()) {
      return standard;
    }
    final hsl = HSLColor.fromColor(accent);
    final onAccent = accent.computeLuminance() >= 0.32
        ? hsl
              .withLightness(0.13)
              .withSaturation(math.min(hsl.saturation, 0.36))
              .toColor()
        : SonePalette.foreground;
    return SoneAccentPalette(
      accent: accent,
      onAccent: onAccent,
      selected: Color.lerp(SonePalette.surface, accent, 0.14)!,
      focusOverlay: accent.withValues(alpha: 0.18),
      hoverRowFocus: accent.withValues(alpha: 0.16),
      controlFocus: accent.withValues(alpha: 0.20),
    );
  }

  final Color accent;
  final Color onAccent;
  final Color selected;
  final Color focusOverlay;
  final Color hoverRowFocus;
  final Color controlFocus;

  @override
  SoneAccentPalette copyWith({
    Color? accent,
    Color? onAccent,
    Color? selected,
    Color? focusOverlay,
    Color? hoverRowFocus,
    Color? controlFocus,
  }) => SoneAccentPalette(
    accent: accent ?? this.accent,
    onAccent: onAccent ?? this.onAccent,
    selected: selected ?? this.selected,
    focusOverlay: focusOverlay ?? this.focusOverlay,
    hoverRowFocus: hoverRowFocus ?? this.hoverRowFocus,
    controlFocus: controlFocus ?? this.controlFocus,
  );

  @override
  SoneAccentPalette lerp(covariant SoneAccentPalette? other, double t) {
    if (other == null) return this;
    return SoneAccentPalette(
      accent: Color.lerp(accent, other.accent, t)!,
      onAccent: Color.lerp(onAccent, other.onAccent, t)!,
      selected: Color.lerp(selected, other.selected, t)!,
      focusOverlay: Color.lerp(focusOverlay, other.focusOverlay, t)!,
      hoverRowFocus: Color.lerp(hoverRowFocus, other.hoverRowFocus, t)!,
      controlFocus: Color.lerp(controlFocus, other.controlFocus, t)!,
    );
  }
}

abstract final class SoneSpace {
  static const double xs = 4, sm = 8, md = 12, lg = 16, xl = 24, xxl = 32;
}

abstract final class SoneRadius {
  static const double panel = 12, artwork = 6, control = 8, pill = 999;
}

abstract final class SoneType {
  static const caption = TextStyle(color: SonePalette.muted, fontSize: 12);
  static const eyebrow = TextStyle(
    color: SonePalette.dim,
    fontSize: 10.5,
    fontWeight: FontWeight.w600,
    letterSpacing: 1,
  );
  static const time = TextStyle(
    color: SonePalette.muted,
    fontSize: 11,
    fontFeatures: tabularFigures,
  );
  static const metadata = TextStyle(color: SonePalette.muted, fontSize: 13);
  static const body = TextStyle(fontSize: 14, fontWeight: FontWeight.w500);
  static const title = TextStyle(fontSize: 14, fontWeight: FontWeight.w600);
  static const sectionTitle = TextStyle(
    fontSize: 16,
    fontWeight: FontWeight.w700,
  );
  static const headline = TextStyle(
    fontSize: 30,
    fontWeight: FontWeight.w700,
    letterSpacing: -0.65,
    height: 1.12,
  );
  static const wordmark = TextStyle(
    fontSize: 26,
    fontWeight: FontWeight.w800,
    letterSpacing: -0.8,
    height: 1.05,
  );
}

const tabularFigures = <FontFeature>[FontFeature.tabularFigures()];

String formatDuration(Duration duration) {
  final seconds = duration.inSeconds;
  final minutes = (seconds ~/ 60).toString();
  return '$minutes:${(seconds % 60).toString().padLeft(2, '0')}';
}

const _inputBorder = OutlineInputBorder(
  borderRadius: BorderRadius.all(Radius.circular(SoneRadius.control)),
  borderSide: BorderSide(color: SonePalette.fieldBorder),
);

const _errorColor = Color(0xFFE06C75);

final _themeCache = <int, ThemeData>{};

ThemeData buildSoneTheme([Color accent = SonePalette.accent]) {
  final key = accent.toARGB32();
  final cached = _themeCache.remove(key);
  if (cached != null) {
    _themeCache[key] = cached;
    return cached;
  }
  final palette = SoneAccentPalette.fromAccent(accent);
  final theme = ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    colorScheme: ColorScheme.dark(
      primary: palette.accent,
      onPrimary: palette.onAccent,
      surface: SonePalette.surface,
      onSurface: SonePalette.foreground,
      onSurfaceVariant: SonePalette.muted,
      surfaceContainerHighest: SonePalette.elevated,
      outline: SonePalette.border,
    ),
    scaffoldBackgroundColor: SonePalette.background,
    canvasColor: SonePalette.surface,
    dividerColor: SonePalette.border,
    dividerTheme: const DividerThemeData(
      color: SonePalette.border,
      thickness: 1,
    ),
    focusColor: palette.controlFocus,
    hoverColor: SonePalette.hover,
    highlightColor: SonePalette.hover.withValues(alpha: 0.72),
    splashColor: palette.accent.withValues(alpha: 0.14),
    splashFactory: InkRipple.splashFactory,
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(SoneRadius.control)),
        ),
        overlayColor: palette.accent.withValues(alpha: 0.14),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(SoneRadius.control)),
        ),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: SonePalette.foreground,
        side: BorderSide(color: SonePalette.border.withValues(alpha: 0.85)),
        padding: const EdgeInsets.symmetric(
          horizontal: SoneSpace.md,
          vertical: SoneSpace.sm + 2,
        ),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(SoneRadius.control)),
        ),
        overlayColor: palette.accent.withValues(alpha: 0.12),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: SonePalette.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.all(Radius.circular(SoneRadius.panel)),
        side: BorderSide(color: SonePalette.border.withValues(alpha: 0.8)),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return SonePalette.dim;
        if (states.contains(WidgetState.selected)) return palette.onAccent;
        return SonePalette.muted;
      }),
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return SonePalette.surface;
        if (states.contains(WidgetState.selected)) return palette.accent;
        return SonePalette.surface;
      }),
      trackOutlineColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return Colors.transparent;
        return SonePalette.border;
      }),
    ),
    checkboxTheme: CheckboxThemeData(
      fillColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return states.contains(WidgetState.disabled)
              ? SonePalette.border
              : palette.accent;
        }
        return Colors.transparent;
      }),
      checkColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return SonePalette.dim;
        return palette.onAccent;
      }),
      side: WidgetStateBorderSide.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return BorderSide.none;
        return BorderSide(
          color: states.contains(WidgetState.disabled)
              ? SonePalette.border
              : SonePalette.muted,
          width: 1.5,
        );
      }),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(4)),
      ),
    ),
    inputDecorationTheme: InputDecorationThemeData(
      hintStyle: SoneType.metadata.copyWith(color: SonePalette.dim),
      labelStyle: SoneType.metadata.copyWith(color: SonePalette.muted),
      floatingLabelStyle: SoneType.caption.copyWith(color: palette.accent),
      filled: true,
      fillColor: SonePalette.field,
      border: _inputBorder,
      enabledBorder: _inputBorder,
      disabledBorder: _inputBorder.copyWith(
        borderSide: BorderSide(
          color: SonePalette.fieldBorder.withValues(alpha: 0.55),
        ),
      ),
      focusedBorder: _inputBorder.copyWith(
        borderSide: BorderSide(color: palette.accent.withValues(alpha: 0.85)),
      ),
      errorBorder: _inputBorder.copyWith(
        borderSide: const BorderSide(color: _errorColor),
      ),
      focusedErrorBorder: _inputBorder.copyWith(
        borderSide: const BorderSide(color: _errorColor),
      ),
      prefixIconColor: SonePalette.muted,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
    ),
    sliderTheme: SliderThemeData(
      trackHeight: 4,
      trackShape: const RoundedRectSliderTrackShape(),
      activeTrackColor: palette.accent,
      inactiveTrackColor: SonePalette.border,
      disabledActiveTrackColor: SonePalette.border,
      disabledInactiveTrackColor: SonePalette.border,
      thumbColor: palette.accent,
      disabledThumbColor: SonePalette.border,
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
      overlayShape: const RoundSliderOverlayShape(overlayRadius: 15),
      overlayColor: palette.focusOverlay,
      showValueIndicator: ShowValueIndicator.onDrag,
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: palette.accent,
      linearTrackColor: SonePalette.border,
      circularTrackColor: SonePalette.border,
      linearMinHeight: 5,
      stopIndicatorColor: Colors.transparent,
      trackGap: 0,
      borderRadius: const BorderRadius.all(Radius.circular(999)),
    ),
    extensions: <ThemeExtension<dynamic>>[palette],
  );
  final built = theme.copyWith(
    textTheme: theme.textTheme.apply(
      bodyColor: SonePalette.foreground,
      displayColor: SonePalette.foreground,
    ),
    popupMenuTheme: const PopupMenuThemeData(
      color: SonePalette.elevated,
      elevation: 0,
      shadowColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(SoneRadius.control)),
        side: BorderSide(color: SonePalette.border),
      ),
    ),
    tooltipTheme: const TooltipThemeData(
      waitDuration: Duration(milliseconds: 420),
      decoration: BoxDecoration(
        color: SonePalette.elevated,
        borderRadius: BorderRadius.all(Radius.circular(SoneRadius.control)),
      ),
      textStyle: TextStyle(color: SonePalette.foreground, fontSize: 12),
    ),
  );
  if (_themeCache.length >= 8) {
    _themeCache.remove(_themeCache.keys.first);
  }
  return _themeCache[key] = built;
}
