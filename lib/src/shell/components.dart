import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'artwork.dart';
import 'design.dart';

/// Animates a uniform tactile press scale across any interactive block.
final class SonePressScale extends StatelessWidget {
  const SonePressScale({
    required this.pressed,
    required this.child,
    this.scale = 0.975,
    super.key,
  });

  final bool pressed;
  final Widget child;
  final double scale;

  @override
  Widget build(BuildContext context) {
    final disabled = MediaQuery.disableAnimationsOf(context);
    return AnimatedScale(
      scale: !disabled && pressed ? scale : 1,
      duration: const Duration(milliseconds: 90),
      curve: Curves.easeOutCubic,
      child: child,
    );
  }
}

/// Interactive rounded card/row surface with unified whole-block pressed motion.
final class SoneTapCard extends StatefulWidget {
  const SoneTapCard({
    required this.child,
    required this.onTap,
    this.radius = SoneRadius.panel,
    this.color,
    this.border,
    this.shadows,
    this.pressedScale = 0.98,
    this.immediatePress = false,
    super.key,
  });

  final Widget child;
  final VoidCallback? onTap;
  final double radius;
  final Color? color;
  final BoxBorder? border;
  final List<BoxShadow>? shadows;
  final double pressedScale;
  final bool immediatePress;

  @override
  State<SoneTapCard> createState() => _SoneTapCardState();
}

final class _SoneTapCardState extends State<SoneTapCard> {
  bool _pressed = false;

  void _setPressed(bool value) {
    if (_pressed == value || !mounted) return;
    setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(widget.radius);
    final surfaceColor = widget.color ?? Theme.of(context).colorScheme.surface;
    Widget content = Material(
      color: surfaceColor,
      borderRadius: radius,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        borderRadius: radius,
        onTap: widget.onTap,
        onTapCancel: widget.immediatePress ? () => _setPressed(false) : null,
        onHighlightChanged: widget.onTap == null ? null : _setPressed,
        hoverColor: SonePalette.hover,
        highlightColor: SonePalette.hover.withValues(alpha: 0.78),
        splashColor: SonePalette.of(context).accent.withValues(alpha: 0.14),
        child: widget.child,
      ),
    );
    if (widget.border != null || widget.shadows != null) {
      content = DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: radius,
          border: widget.border,
          boxShadow: widget.shadows,
        ),
        child: content,
      );
    }
    if (widget.immediatePress && widget.onTap != null) {
      content = Listener(
        onPointerDown: (_) => _setPressed(true),
        onPointerUp: (_) => _setPressed(false),
        onPointerCancel: (_) => _setPressed(false),
        child: content,
      );
    }
    return SonePressScale(
      pressed: _pressed,
      scale: widget.pressedScale,
      child: content,
    );
  }
}

final class SoneSurface extends StatelessWidget {
  const SoneSurface({
    required this.child,
    this.radius = SoneRadius.panel,
    this.color,
    this.clipBehavior = Clip.antiAlias,
    super.key,
  });

  final Widget child;
  final double radius;
  final Color? color;
  final Clip clipBehavior;

  @override
  Widget build(BuildContext context) {
    final baseColor = color ?? Theme.of(context).colorScheme.surface;
    final resolvedColor = color != null
        ? baseColor
        : switch (AmbientBackdropScope.of(context)) {
            AmbientBackdropMode.off => baseColor,
            AmbientBackdropMode.fullScreen => baseColor.withValues(alpha: 0.56),
            AmbientBackdropMode.topGlow ||
            AmbientBackdropMode.topAndMiniPlayer => baseColor.withValues(
              alpha: 0.68,
            ),
          };
    return Material(
      color: resolvedColor,
      borderRadius: BorderRadius.circular(radius),
      clipBehavior: clipBehavior,
      child: child,
    );
  }
}

/// Underline tab strip used by library sections and the mobile player.
final class SoneTextTabs<T> extends StatelessWidget {
  const SoneTextTabs({
    required this.options,
    required this.selected,
    required this.onSelect,
    this.compact = false,
    this.expanded = false,
    this.prominent = false,
    super.key,
  });

  final List<({T value, String label, Key? key})> options;
  final T selected;
  final ValueChanged<T> onSelect;
  final bool compact;

  /// Splits the available width evenly between tabs.
  final bool expanded;

  /// Uses a larger label and touch target for primary two-tab switches.
  final bool prominent;

  Widget _option(
    BuildContext context,
    ({T value, String label, Key? key}) option,
  ) {
    final isSelected = selected == option.value;
    final palette = SonePalette.of(context);
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          option.label,
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.titleSmall?.copyWith(
            color: isSelected ? SonePalette.foreground : SonePalette.muted,
            fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
            fontSize: prominent ? 16 : (compact ? 14 : 15),
          ),
        ),
        const SizedBox(height: 5),
        AnimatedContainer(
          duration: disableAnimations
              ? Duration.zero
              : const Duration(milliseconds: 180),
          height: 2,
          decoration: BoxDecoration(
            color: isSelected ? palette.accent : Colors.transparent,
            borderRadius: BorderRadius.circular(SoneRadius.pill),
          ),
        ),
      ],
    );
    return Semantics(
      button: true,
      selected: isSelected,
      child: InkWell(
        key: option.key,
        borderRadius: BorderRadius.circular(SoneRadius.control),
        onTap: () => onSelect(option.value),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: SoneSpace.sm,
            vertical: prominent ? SoneSpace.sm : SoneSpace.xs + 2,
          ),
          child: expanded ? content : IntrinsicWidth(child: content),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final items = [for (final option in options) _option(context, option)];
    if (expanded) {
      return Row(
        spacing: compact ? SoneSpace.xs : SoneSpace.sm,
        children: [for (final item in items) Expanded(child: item)],
      );
    }
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        spacing: compact ? SoneSpace.xs : SoneSpace.sm,
        children: items,
      ),
    );
  }
}

final class SoneIconButton extends StatefulWidget {
  const SoneIconButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.size = 48,
    this.iconSize = 22,
    this.selected,
    this.filled = false,
    this.backgroundColor,
    this.spinning = false,
    super.key,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final double size, iconSize;
  final bool? selected;
  final bool filled;
  final Color? backgroundColor;
  final bool spinning;

  @override
  State<SoneIconButton> createState() => _SoneIconButtonState();
}

final class _SoneIconButtonState extends State<SoneIconButton> {
  final _states = WidgetStatesController();
  bool _pressed = false;

  @override
  void initState() {
    super.initState();
    _states.addListener(_onStatesChanged);
  }

  void _onStatesChanged() {
    final pressed = _states.value.contains(WidgetState.pressed);
    if (pressed != _pressed && mounted) {
      setState(() => _pressed = pressed);
    }
  }

  @override
  void dispose() {
    _states.removeListener(_onStatesChanged);
    _states.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final style = IconButton.styleFrom(
      visualDensity: VisualDensity.standard,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      fixedSize: Size.square(widget.size),
      minimumSize: Size.zero,
      padding: EdgeInsets.zero,
      foregroundColor: widget.filled
          ? SonePalette.background
          : widget.selected == true
          ? colors.primary
          : colors.onSurfaceVariant,
      backgroundColor:
          widget.backgroundColor ?? (widget.filled ? colors.onSurface : null),
      disabledBackgroundColor: widget.filled
          ? colors.surfaceContainerHighest
          : null,
      disabledForegroundColor: SonePalette.dim,
    );
    final icon = Icon(widget.icon);
    final animatedIcon = widget.spinning ? SoneSpinningIcon(child: icon) : icon;
    final button = widget.filled
        ? IconButton.filled(
            icon: animatedIcon,
            iconSize: widget.iconSize,
            tooltip: widget.tooltip,
            onPressed: widget.onPressed,
            statesController: _states,
            style: style,
          )
        : IconButton(
            icon: animatedIcon,
            iconSize: widget.iconSize,
            tooltip: widget.tooltip,
            isSelected: widget.selected,
            onPressed: widget.onPressed,
            statesController: _states,
            style: style,
          );
    return SonePressScale(
      pressed: _pressed && widget.onPressed != null,
      scale: 0.91,
      child: button,
    );
  }
}

/// Spins [child] continuously unless platform animations are disabled.
final class SoneSpinningIcon extends StatefulWidget {
  const SoneSpinningIcon({required this.child, super.key});
  final Widget child;

  @override
  State<SoneSpinningIcon> createState() => _SoneSpinningIconState();
}

final class _SoneSpinningIconState extends State<SoneSpinningIcon>
    with SingleTickerProviderStateMixin {
  late final _rotation = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 960),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _rotation.stop();
      _rotation.value = 0;
    } else if (!_rotation.isAnimating) {
      _rotation.repeat();
    }
  }

  @override
  void dispose() {
    _rotation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MediaQuery.disableAnimationsOf(context)
      ? widget.child
      : RotationTransition(turns: _rotation, child: widget.child);
}

final class SoneSearchField extends StatelessWidget {
  const SoneSearchField({
    required this.controller,
    required this.focusNode,
    required this.hint,
    required this.label,
    required this.clearLabel,
    required this.onChanged,
    this.onSubmitted,
    this.floating = false,
    super.key,
  });

  final TextEditingController controller;
  final FocusNode? focusNode;
  final String hint, label, clearLabel;
  final ValueChanged<String> onChanged;
  final ValueChanged<String>? onSubmitted;
  final bool floating;

  static final _searchBorder = OutlineInputBorder(
    borderRadius: const BorderRadius.all(Radius.circular(SoneRadius.control)),
    borderSide: BorderSide(color: SonePalette.border.withValues(alpha: 0.55)),
  );

  static final _floatingBorder = OutlineInputBorder(
    borderRadius: const BorderRadius.all(Radius.circular(26)),
    borderSide: BorderSide(color: SonePalette.border.withValues(alpha: 0.72)),
  );

  @override
  Widget build(BuildContext context) {
    final accent = SonePalette.of(context).accent;
    final field = Semantics(
      label: label,
      child: TextField(
        controller: controller,
        focusNode: focusNode,
        textInputAction: TextInputAction.search,
        onChanged: onChanged,
        onSubmitted: onSubmitted ?? (_) => focusNode?.unfocus(),
        onTapOutside: (_) => focusNode?.unfocus(),
        style: SoneType.body,
        decoration: InputDecoration(
          hintText: hint,
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 14,
            vertical: 11,
          ),
          prefixIcon: const Icon(Icons.search_rounded, size: 19),
          prefixIconConstraints: const BoxConstraints(
            minWidth: 40,
            minHeight: 38,
            maxHeight: 38,
          ),
          border: floating ? _floatingBorder : _searchBorder,
          enabledBorder: floating ? _floatingBorder : _searchBorder,
          focusedBorder: (floating ? _floatingBorder : _searchBorder).copyWith(
            borderSide: BorderSide(color: accent.withValues(alpha: 0.85)),
          ),
          fillColor: floating ? SonePalette.elevated : SonePalette.surface,
          suffixIcon: ValueListenableBuilder<TextEditingValue>(
            valueListenable: controller,
            builder: (context, value, _) => value.text.isEmpty
                ? const SizedBox(width: 0, height: 38)
                : Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: SoneIconButton(
                      icon: Icons.close_rounded,
                      size: 32,
                      iconSize: 18,
                      tooltip: clearLabel,
                      onPressed: () {
                        controller.clear();
                        onChanged('');
                        focusNode?.requestFocus();
                      },
                    ),
                  ),
          ),
          suffixIconConstraints: const BoxConstraints(
            minHeight: 38,
            maxHeight: 38,
          ),
        ),
      ),
    );
    if (!floating) return field;
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: const BorderRadius.all(Radius.circular(26)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.42),
            blurRadius: 14,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: field,
    );
  }
}

final class SoneFieldGroup extends StatelessWidget {
  const SoneFieldGroup({required this.label, required this.child, super.key});

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Text(
            label,
            style: SoneType.caption.copyWith(
              color: SonePalette.muted,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
        const SizedBox(height: 6),
        child,
      ],
    );
  }
}

final class SoneFilterButton extends StatefulWidget {
  const SoneFilterButton({
    required this.label,
    required this.selected,
    required this.compact,
    required this.onPressed,
    super.key,
  });

  final String label;
  final bool selected, compact;
  final VoidCallback onPressed;

  @override
  State<SoneFilterButton> createState() => _SoneFilterButtonState();
}

final class _SoneFilterButtonState extends State<SoneFilterButton> {
  final _states = WidgetStatesController();
  bool _pressed = false;

  @override
  void initState() {
    super.initState();
    _states.addListener(_onStatesChanged);
  }

  void _onStatesChanged() {
    final pressed = _states.value.contains(WidgetState.pressed);
    if (pressed != _pressed && mounted) {
      setState(() => _pressed = pressed);
    }
  }

  @override
  void dispose() {
    _states.removeListener(_onStatesChanged);
    _states.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Semantics(
      selected: widget.selected,
      child: SonePressScale(
        pressed: _pressed,
        scale: 0.955,
        child: TextButton(
          onPressed: widget.onPressed,
          statesController: _states,
          style: TextButton.styleFrom(
            backgroundColor: widget.selected
                ? colors.primary
                : colors.surfaceContainerHighest,
            foregroundColor: widget.selected
                ? colors.onPrimary
                : colors.onSurfaceVariant,
            minimumSize: Size(0, widget.compact ? 38 : 34),
            padding: EdgeInsets.symmetric(
              horizontal: widget.compact ? 9 : SoneSpace.lg,
            ),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.standard,
            textStyle: theme.textTheme.labelLarge?.merge(
              SoneType.title.copyWith(fontSize: widget.compact ? 12.5 : 13),
            ),
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.all(
                Radius.circular(SoneRadius.control),
              ),
            ),
          ),
          child: Text(widget.label),
        ),
      ),
    );
  }
}

/// The Sone symbol: the rounded sage tile with the S used by the app icon.
///
/// Geometry is shared with `docs/brand/sone-app-icon.svg`; keep both in sync.
final class SoneMark extends StatelessWidget {
  const SoneMark({this.size = 34, super.key});

  static const _canvas = 256.0;
  static const _tileRadius = 56.0;

  final double size;

  @override
  Widget build(BuildContext context) {
    final palette = SonePalette.of(context);
    return Semantics(
      label: 'Sone',
      image: true,
      child: SizedBox.square(
        dimension: size,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: palette.accent,
            borderRadius: BorderRadius.circular(size * _tileRadius / _canvas),
          ),
          child: CustomPaint(painter: _SoneMarkPainter(palette.onAccent)),
        ),
      ),
    );
  }
}

final class _SoneMarkPainter extends CustomPainter {
  const _SoneMarkPainter(this.color);

  final Color color;
  static const _halfPi = math.pi / 2;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.shortestSide / 256;
    final path = Path()..moveTo(204 * scale, 34 * scale);

    void lineTo(double x, double y) => path.lineTo(x * scale, y * scale);
    void turn(double cx, double cy, double radius, double start, double sweep) {
      path.arcTo(
        Rect.fromCircle(
          center: Offset(cx * scale, cy * scale),
          radius: radius * scale,
        ),
        start,
        sweep,
        false,
      );
    }

    lineTo(90, 34);
    turn(90, 90, 56, -_halfPi, -math.pi); // outer left bend
    lineTo(166, 146);
    turn(166, 166, 20, -_halfPi, math.pi); // inner right bend
    lineTo(52, 186);
    turn(52, 204, 18, -_halfPi, -math.pi); // bottom cap
    lineTo(166, 222);
    turn(166, 166, 56, _halfPi, -math.pi); // outer right bend
    lineTo(90, 110);
    turn(90, 90, 20, _halfPi, math.pi); // inner left bend
    lineTo(204, 70);
    turn(204, 52, 18, _halfPi, -math.pi); // top cap
    path.close();

    canvas.drawPath(path, Paint()..color = color);
  }

  @override
  bool shouldRepaint(covariant _SoneMarkPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// Pushes a full-screen vertical slide sheet route with transparent backdrop so
/// interactive drag-down dismissal reveals the screen underneath.
///
/// [underlayHeaderHeight] leaves the top safe area and the measured underlay
/// header outside the animation and scrim.
Future<T?> openSoneSheetRoute<T>(
  BuildContext context,
  WidgetBuilder builder, {
  double? underlayHeaderHeight,
}) {
  return Navigator.of(context).push<T>(
    PageRouteBuilder<T>(
      opaque: false,
      barrierColor: Colors.transparent,
      transitionDuration: const Duration(milliseconds: 240),
      reverseTransitionDuration: const Duration(milliseconds: 210),
      pageBuilder: (routeContext, _, _) => builder(routeContext),
      transitionsBuilder: (_, animation, _, child) {
        final curve = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic,
        );
        final transition = SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(0, 1),
            end: Offset.zero,
          ).animate(curve),
          child: child,
        );
        if (underlayHeaderHeight == null) return transition;
        return SafeArea(
          left: false,
          right: false,
          bottom: false,
          child: Padding(
            padding: EdgeInsets.only(top: underlayHeaderHeight),
            child: ClipRect(child: transition),
          ),
        );
      },
    ),
  );
}

/// Keeps bottom chrome in its layout slot while the software keyboard is open
/// on the active route.
final class SoneKeyboardVisibility extends StatelessWidget {
  const SoneKeyboardVisibility({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final routeActive = ModalRoute.isCurrentOf(context) ?? true;
    final visible =
        !routeActive || MediaQuery.viewInsetsOf(context).bottom == 0;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 180);
    return IgnorePointer(
      ignoring: !visible,
      child: ExcludeFocus(
        excluding: !visible,
        child: ExcludeSemantics(
          excluding: !visible,
          child: AnimatedSlide(
            offset: visible ? Offset.zero : const Offset(0, 0.35),
            duration: duration,
            curve: Curves.easeOutCubic,
            child: AnimatedOpacity(
              opacity: visible ? 1 : 0,
              duration: duration,
              curve: Curves.easeOutCubic,
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

/// Smoothly pads bottom-sheet content above the bottom safe area and software
/// keyboard without rebuilding [child] on every inset tick.
final class SoneSheetKeyboardPadding extends StatelessWidget {
  const SoneSheetKeyboardPadding({
    required this.child,
    this.minBottom = SoneSpace.xl,
    this.closedSafeAreaGap = SoneSpace.md,
    this.keyboardSpacing = SoneSpace.lg,
    this.duration = const Duration(milliseconds: 110),
    super.key,
  });

  final Widget child;
  final double minBottom;
  final double closedSafeAreaGap;
  final double keyboardSpacing;
  final Duration duration;

  @override
  Widget build(BuildContext context) {
    final viewPaddingBottom = MediaQuery.viewPaddingOf(context).bottom;
    final viewInsetsBottom = MediaQuery.viewInsetsOf(context).bottom;
    final closedBottom = math.max(
      minBottom,
      viewPaddingBottom + closedSafeAreaGap,
    );
    final targetBottom = viewInsetsBottom > 0
        ? math.max(closedBottom, viewInsetsBottom + keyboardSpacing)
        : closedBottom;
    final effectiveDuration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : duration;
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: targetBottom),
      duration: effectiveDuration,
      curve: Curves.easeOutCubic,
      child: MediaQuery.removeViewInsets(
        removeBottom: true,
        context: context,
        child: child,
      ),
      builder: (context, bottom, child) => Padding(
        padding: EdgeInsets.only(bottom: bottom),
        child: child,
      ),
    );
  }
}

abstract final class SoneSwipeDismissMotion {
  static const snapDuration = Duration(milliseconds: 180);

  static bool shouldDismiss(double offset, double velocity, double height) =>
      offset > math.min(120.0, height * 0.18) || velocity > 550;
}

/// Full-screen modal surface that tracks vertical drag-down gestures (both on
/// the handle/header and when an inner scroll view overscrolls at the top)
/// and pops the current route.
final class SoneSwipeDismissSheet extends StatefulWidget {
  const SoneSwipeDismissSheet({
    required this.scrollController,
    required this.child,
    this.title,
    this.subtitle,
    this.overlay,
    this.backdrop,
    this.compactHeader = false,
    super.key,
  });

  final ScrollController scrollController;
  final Widget child;
  final String? title;
  final String? subtitle;
  final Widget? overlay;
  final Widget? backdrop;
  final bool compactHeader;

  @override
  State<SoneSwipeDismissSheet> createState() => _SoneSwipeDismissSheetState();
}

final class _SoneSwipeDismissSheetState extends State<SoneSwipeDismissSheet>
    with SingleTickerProviderStateMixin {
  late final AnimationController _snapController;
  double _dragOffset = 0;
  double _snapFrom = 0;
  bool _dismissing = false;

  @override
  void initState() {
    super.initState();
    _snapController =
        AnimationController(
          vsync: this,
          duration: SoneSwipeDismissMotion.snapDuration,
        )..addListener(() {
          if (!mounted) return;
          final t = Curves.easeOutCubic.transform(_snapController.value);
          setState(() => _dragOffset = _snapFrom * (1 - t));
        });
  }

  @override
  void dispose() {
    _snapController.dispose();
    super.dispose();
  }

  void _beginSwipe() {
    if (_dismissing) return;
    _snapController.stop();
  }

  void _dragBy(double deltaY) {
    if (_dismissing) return;
    final next = math.max(0.0, _dragOffset + deltaY);
    if (next != _dragOffset) {
      setState(() => _dragOffset = next);
    }
  }

  void _endSwipe(double velocityY) {
    if (_dismissing || _dragOffset == 0) return;
    final height = MediaQuery.sizeOf(context).height;
    if (SoneSwipeDismissMotion.shouldDismiss(_dragOffset, velocityY, height)) {
      unawaited(_dismiss());
      return;
    }
    _snapBack();
  }

  Future<void> _dismiss() async {
    final route = ModalRoute.of(context);
    _dismissing = true;
    await Navigator.maybePop(context);
    // A PopScope (such as active track selection) can consume the attempt.
    if (!mounted || route?.isCurrent == false) return;
    _dismissing = false;
    _snapBack();
  }

  void _snapBack() {
    if (MediaQuery.disableAnimationsOf(context)) {
      setState(() => _dragOffset = 0);
      return;
    }
    if (_dragOffset > 0) {
      _snapFrom = _dragOffset;
      _snapController.forward(from: 0);
    }
  }

  Widget _swipeTarget({required Widget child, bool requireScrollTop = false}) =>
      GestureDetector(
        behavior: HitTestBehavior.translucent,
        onVerticalDragStart: (_) => _beginSwipe(),
        onVerticalDragUpdate: (details) {
          final sc = widget.scrollController;
          if (!requireScrollTop ||
              !sc.hasClients ||
              sc.offset <= 0.5 ||
              _dragOffset > 0) {
            _dragBy(details.delta.dy);
          }
        },
        onVerticalDragEnd: (details) =>
            _endSwipe(details.velocity.pixelsPerSecond.dy),
        onVerticalDragCancel: () {
          if (!_dismissing) _snapBack();
        },
        child: child,
      );

  @override
  Widget build(BuildContext context) {
    final scrimOpacity = (1 - (_dragOffset / 340)).clamp(0.0, 1.0) * 0.55;
    final topRadius = _dragOffset > 0 ? SoneRadius.panel + 10 : 0.0;

    final sheetBody = RepaintBoundary(
      child: ColoredBox(
        color: SonePalette.background,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (widget.backdrop != null) widget.backdrop!,
            Scaffold(
              // Editors own their IME insets; keep the sheet behind them stable.
              resizeToAvoidBottomInset: false,
              backgroundColor: widget.backdrop == null
                  ? SonePalette.background
                  : Colors.transparent,
              body: SafeArea(
                maintainBottomViewPadding: true,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _swipeTarget(
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(
                          SoneSpace.lg,
                          widget.compactHeader ? SoneSpace.xs : SoneSpace.sm,
                          SoneSpace.lg,
                          widget.compactHeader
                              ? 0
                              : widget.title != null
                              ? SoneSpace.xs
                              : SoneSpace.sm,
                        ),
                        child: Column(
                          children: [
                            Container(
                              width: 38,
                              height: 4,
                              decoration: BoxDecoration(
                                color: SonePalette.dim.withValues(alpha: 0.65),
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                            if (widget.title != null) ...[
                              SizedBox(
                                height: widget.compactHeader
                                    ? SoneSpace.xs
                                    : SoneSpace.sm,
                              ),
                              Text(
                                widget.title!,
                                textAlign: TextAlign.center,
                                style: SoneType.title.copyWith(fontSize: 15),
                              ),
                            ],
                            if (widget.subtitle != null)
                              Text(
                                widget.subtitle!,
                                textAlign: TextAlign.center,
                                style: SoneType.caption.copyWith(fontSize: 11),
                              ),
                          ],
                        ),
                      ),
                    ),
                    Expanded(
                      child: _swipeTarget(
                        requireScrollTop: true,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            NotificationListener<ScrollNotification>(
                              onNotification: (notification) {
                                if (notification is OverscrollNotification &&
                                    notification.overscroll < 0 &&
                                    notification.dragDetails != null) {
                                  _beginSwipe();
                                  _dragBy(-notification.overscroll);
                                } else if (notification
                                        is ScrollEndNotification &&
                                    _dragOffset > 0) {
                                  _endSwipe(
                                    notification.dragDetails?.primaryVelocity ??
                                        0,
                                  );
                                }
                                return false;
                              },
                              child: widget.child,
                            ),
                            ?widget.overlay,
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );

    return Stack(
      fit: StackFit.expand,
      children: [
        IgnorePointer(
          child: ColoredBox(
            color: Colors.black.withValues(alpha: scrimOpacity),
          ),
        ),
        Transform.translate(
          offset: Offset(0, _dragOffset),
          child: ClipRRect(
            borderRadius: BorderRadius.vertical(
              top: Radius.circular(topRadius),
            ),
            clipBehavior: topRadius > 0 ? Clip.antiAlias : Clip.none,
            child: sheetBody,
          ),
        ),
      ],
    );
  }
}
