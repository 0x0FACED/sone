import 'package:flutter/material.dart';

abstract final class SonePalette {
  static const background = Color(0xFF131417);
  static const surface = Color(0xFF1B1D21);
  static const elevated = Color(0xFF24272C);
  static const border = Color(0xFF33373E);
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
}

abstract final class SoneSpace {
  static const double xs = 4, sm = 8, md = 12, lg = 16, xl = 24, xxl = 32;
}

abstract final class SoneRadius {
  static const double panel = 12, artwork = 6, control = 8;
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
  borderSide: BorderSide(color: SonePalette.border),
);

ThemeData buildSoneTheme() {
  final theme = ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    colorScheme: const ColorScheme.dark(
      primary: SonePalette.accent,
      onPrimary: SonePalette.onAccent,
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
    focusColor: SonePalette.controlFocus,
    hoverColor: SonePalette.hover,
    highlightColor: SonePalette.hover.withValues(alpha: 0.72),
    splashColor: SonePalette.accent.withValues(alpha: 0.14),
    splashFactory: InkRipple.splashFactory,
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(SoneRadius.control)),
        ),
        overlayColor: SonePalette.accent.withValues(alpha: 0.14),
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
        overlayColor: SonePalette.accent.withValues(alpha: 0.12),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return SonePalette.dim;
        if (states.contains(WidgetState.selected)) return SonePalette.onAccent;
        return SonePalette.muted;
      }),
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return SonePalette.surface;
        if (states.contains(WidgetState.selected)) return SonePalette.accent;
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
              : SonePalette.accent;
        }
        return Colors.transparent;
      }),
      checkColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return SonePalette.dim;
        return SonePalette.onAccent;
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
      filled: true,
      fillColor: SonePalette.elevated,
      enabledBorder: _inputBorder,
      focusedBorder: _inputBorder.copyWith(
        borderSide: const BorderSide(color: SonePalette.accent),
      ),
      prefixIconColor: SonePalette.muted,
      contentPadding: const EdgeInsets.symmetric(vertical: SoneSpace.md),
    ),
    sliderTheme: SliderThemeData(
      trackHeight: 4,
      trackShape: const RoundedRectSliderTrackShape(),
      activeTrackColor: SonePalette.accent,
      inactiveTrackColor: SonePalette.border,
      disabledActiveTrackColor: SonePalette.border,
      disabledInactiveTrackColor: SonePalette.border,
      thumbColor: SonePalette.accent,
      disabledThumbColor: SonePalette.border,
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
      overlayShape: const RoundSliderOverlayShape(overlayRadius: 15),
      overlayColor: SonePalette.focusOverlay,
      showValueIndicator: ShowValueIndicator.onDrag,
    ),
    progressIndicatorTheme: const ProgressIndicatorThemeData(
      color: SonePalette.accent,
      linearTrackColor: SonePalette.border,
      circularTrackColor: SonePalette.border,
      linearMinHeight: 5,
      stopIndicatorColor: Colors.transparent,
      trackGap: 0,
      borderRadius: BorderRadius.all(Radius.circular(999)),
    ),
  );
  return theme.copyWith(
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
}
