import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show RenderAbstractViewport, ScrollDirection;

import '../../l10n/generated/app_localizations.dart';
import '../lyrics.dart';
import 'components.dart';
import 'design.dart';

/// Compact segmented pill used in player panels to toggle Queue/Cover and Lyrics.
final class SoneSegmentedTabs<T> extends StatelessWidget {
  const SoneSegmentedTabs({
    required this.options,
    required this.selected,
    required this.onSelect,
    super.key,
  });

  final List<({T value, String label, Key? key})> options;
  final T selected;
  final ValueChanged<T> onSelect;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: SonePalette.background.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(SoneRadius.control + 2),
        border: Border.all(color: SonePalette.border.withValues(alpha: 0.7)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(3),
        child: Row(
          children: [
            for (final option in options)
              Expanded(
                child: _TabPill(
                  key: option.key,
                  label: option.label,
                  selected: option.value == selected,
                  onTap: () => onSelect(option.value),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

final class _TabPill extends StatefulWidget {
  const _TabPill({
    required this.label,
    required this.selected,
    required this.onTap,
    super.key,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_TabPill> createState() => _TabPillState();
}

final class _TabPillState extends State<_TabPill> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final accent = SonePalette.of(context);
    final background = widget.selected
        ? accent.selected
        : _hovered
        ? SonePalette.hover.withValues(alpha: 0.6)
        : Colors.transparent;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Semantics(
        button: true,
        selected: widget.selected,
        label: widget.label,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: widget.onTap,
            borderRadius: BorderRadius.circular(SoneRadius.control),
            child: AnimatedContainer(
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : const Duration(milliseconds: 140),
              curve: Curves.easeOutCubic,
              padding: const EdgeInsets.symmetric(
                horizontal: SoneSpace.sm,
                vertical: 6,
              ),
              decoration: BoxDecoration(
                color: background,
                borderRadius: BorderRadius.circular(SoneRadius.control),
                border: widget.selected
                    ? Border.all(color: accent.accent.withValues(alpha: 0.22))
                    : null,
              ),
              child: Text(
                widget.label,
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: DefaultTextStyle.of(context).style
                    .merge(SoneType.caption)
                    .copyWith(
                      color: widget.selected
                          ? accent.accent
                          : SonePalette.muted,
                      fontWeight: widget.selected
                          ? FontWeight.w600
                          : FontWeight.w500,
                    ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Interactive karaoke & plain-text lyrics surface synchronized to playback [position].
final class LyricsView extends StatefulWidget {
  const LyricsView({
    required this.state,
    required this.position,
    required this.canSeek,
    required this.onSeek,
    required this.onRefresh,
    this.isPlaying = false,
    this.compact = false,
    super.key,
  });

  final ValueListenable<LyricsViewState> state;
  final ValueListenable<Duration> position;
  final bool canSeek;
  final ValueChanged<Duration> onSeek;
  final VoidCallback onRefresh;
  final bool isPlaying;
  final bool compact;

  @override
  State<LyricsView> createState() => _LyricsViewState();
}

final class _LyricsViewState extends State<LyricsView> {
  final _scrollController = ScrollController();
  final _lineChangeWatch = Stopwatch();
  List<GlobalKey> _lineKeys = const [];
  String? _lastTrackKey;
  TrackLyrics? _lastLyrics;
  int _activeIndex = -1;
  bool _manualOverride = false;
  bool _isAutoScrolling = false;
  int _scrollGen = 0;
  int? _pendingScrollIndex;
  bool _pendingScrollJump = false;
  bool _scrollScheduled = false;
  double _lastViewportHeight = 0;
  Timer? _resumeTimer;
  Timer? _nextLineTimer;

  static const _normalScrollDuration = Duration(milliseconds: 210);
  static const _rapidScrollDuration = Duration(milliseconds: 120);
  static const _rapidLineThreshold = Duration(milliseconds: 450);
  static const _lookaheadWindow = Duration(milliseconds: 500);

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_onStateChanged);
    widget.position.addListener(_onPositionChanged);
    _syncFromState(initial: true);
  }

  @override
  void didUpdateWidget(LyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) {
      oldWidget.state.removeListener(_onStateChanged);
      widget.state.addListener(_onStateChanged);
      _syncFromState(initial: true);
    }
    if (oldWidget.position != widget.position) {
      oldWidget.position.removeListener(_onPositionChanged);
      widget.position.addListener(_onPositionChanged);
      _onPositionChanged();
    } else if (oldWidget.isPlaying != widget.isPlaying) {
      if (widget.isPlaying) {
        _scheduleNextLineTimer(
          widget.state.value.lyrics,
          widget.position.value,
        );
      } else {
        _nextLineTimer?.cancel();
        _nextLineTimer = null;
      }
    }
  }

  @override
  void dispose() {
    _resumeTimer?.cancel();
    _nextLineTimer?.cancel();
    widget.state.removeListener(_onStateChanged);
    widget.position.removeListener(_onPositionChanged);
    _scrollController.dispose();
    super.dispose();
  }

  void _onStateChanged() {
    _syncFromState(initial: false);
    if (mounted) setState(() {});
  }

  void _syncFromState({required bool initial}) {
    final current = widget.state.value;
    final lyrics = current.lyrics;
    final trackChanged = current.trackKey != _lastTrackKey;
    final lyricsChanged = !identical(lyrics, _lastLyrics);

    if (trackChanged || lyricsChanged) {
      _lastTrackKey = current.trackKey;
      _lastLyrics = lyrics;
      _manualOverride = false;
      _resumeTimer?.cancel();
      _nextLineTimer?.cancel();
      _nextLineTimer = null;
      _lineChangeWatch
        ..reset()
        ..start();
      final count = lyrics?.syncedLines.length ?? 0;
      _lineKeys = List<GlobalKey>.generate(count, (_) => GlobalKey());
      _activeIndex = lyrics?.activeLineIndex(widget.position.value) ?? -1;
      if (_scrollController.hasClients && trackChanged && _activeIndex < 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_scrollController.hasClients) return;
          final gen = ++_scrollGen;
          _isAutoScrolling = true;
          try {
            _scrollController.jumpTo(0);
          } finally {
            if (gen == _scrollGen) _isAutoScrolling = false;
          }
        });
      } else if (_activeIndex >= 0) {
        _scheduleScroll(_activeIndex, jump: initial || trackChanged);
      }
      _scheduleNextLineTimer(lyrics, widget.position.value);
    }
  }

  void _onPositionChanged() {
    final lyrics = widget.state.value.lyrics;
    if (lyrics == null || !lyrics.isSynced) {
      _nextLineTimer?.cancel();
      _nextLineTimer = null;
      return;
    }
    final pos = widget.position.value;
    final nextIndex = lyrics.activeLineIndex(pos);
    if (nextIndex != _activeIndex) {
      final rapid =
          _isAutoScrolling ||
          (_lineChangeWatch.isRunning &&
              _lineChangeWatch.elapsed < _rapidLineThreshold);
      _lineChangeWatch
        ..reset()
        ..start();
      setState(() => _activeIndex = nextIndex);
      if (!_manualOverride && nextIndex >= 0) {
        _scheduleScroll(nextIndex, rapid: rapid);
      }
    }
    _scheduleNextLineTimer(lyrics, pos);
  }

  void _scheduleNextLineTimer(TrackLyrics? lyrics, Duration anchorPosition) {
    _nextLineTimer?.cancel();
    _nextLineTimer = null;
    if (!widget.isPlaying || lyrics == null || !lyrics.isSynced) return;
    final nextIndex = _activeIndex + 1;
    if (nextIndex < 0 || nextIndex >= lyrics.syncedLines.length) return;
    final delay = lyrics.syncedLines[nextIndex].timestamp - anchorPosition;
    if (delay <= Duration.zero || delay > _lookaheadWindow) return;
    _nextLineTimer = Timer(delay, () {
      _nextLineTimer = null;
      if (!mounted || !widget.isPlaying) return;
      final currentLyrics = widget.state.value.lyrics;
      if (!identical(currentLyrics, lyrics)) return;
      if (nextIndex <= _activeIndex || nextIndex >= lyrics.syncedLines.length) {
        return;
      }
      final rapid =
          _isAutoScrolling ||
          (_lineChangeWatch.isRunning &&
              _lineChangeWatch.elapsed < _rapidLineThreshold);
      _lineChangeWatch
        ..reset()
        ..start();
      setState(() => _activeIndex = nextIndex);
      if (!_manualOverride) {
        _scheduleScroll(nextIndex, rapid: rapid);
      }
      _scheduleNextLineTimer(lyrics, lyrics.syncedLines[nextIndex].timestamp);
    });
  }

  bool _pendingScrollRapid = false;

  void _scheduleScroll(int index, {bool jump = false, bool rapid = false}) {
    _pendingScrollIndex = index;
    _pendingScrollJump = _pendingScrollJump || jump;
    _pendingScrollRapid = _pendingScrollRapid || rapid;
    if (_scrollScheduled) return;
    _scrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollScheduled = false;
      final targetIndex = _pendingScrollIndex;
      final shouldJump = _pendingScrollJump;
      final isRapid = _pendingScrollRapid;
      _pendingScrollIndex = null;
      _pendingScrollJump = false;
      _pendingScrollRapid = false;
      if (targetIndex != null) {
        unawaited(_scrollToLine(targetIndex, jump: shouldJump, rapid: isRapid));
      }
    });
  }

  Future<void> _scrollToLine(
    int index, {
    bool jump = false,
    bool rapid = false,
  }) async {
    if (!mounted || index < 0 || index >= _lineKeys.length) return;
    if (!_scrollController.hasClients) return;
    final lineContext = _lineKeys[index].currentContext;
    if (lineContext == null) return;
    final renderObject = lineContext.findRenderObject();
    if (renderObject == null || !renderObject.attached) return;
    final viewport = RenderAbstractViewport.maybeOf(renderObject);
    if (viewport == null) return;

    final pos = _scrollController.position;
    final rawOffset = viewport.getOffsetToReveal(renderObject, 0.36).offset;
    final target = rawOffset.clamp(pos.minScrollExtent, pos.maxScrollExtent);
    if ((pos.pixels - target).abs() < 1.5) return;

    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final gen = ++_scrollGen;
    _isAutoScrolling = true;
    try {
      if (jump || reduceMotion) {
        _scrollController.jumpTo(target);
      } else {
        await _scrollController.animateTo(
          target,
          duration: rapid ? _rapidScrollDuration : _normalScrollDuration,
          curve: rapid ? Curves.linearToEaseOut : Curves.easeOutCubic,
        );
      }
    } finally {
      if (gen == _scrollGen) {
        _isAutoScrolling = false;
      }
    }
  }

  void _onUserScrolled() {
    if (_isAutoScrolling) return;
    final lyrics = widget.state.value.lyrics;
    if (lyrics == null || !lyrics.isSynced) return;
    if (!_manualOverride) {
      setState(() => _manualOverride = true);
    }
    _resumeTimer?.cancel();
    _resumeTimer = Timer(const Duration(seconds: 4), _resumeAutoScroll);
  }

  void _resumeAutoScroll() {
    _resumeTimer?.cancel();
    if (!mounted) return;
    if (_manualOverride) {
      setState(() => _manualOverride = false);
    }
    if (_activeIndex >= 0) {
      _scheduleScroll(_activeIndex);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return ValueListenableBuilder<LyricsViewState>(
      valueListenable: widget.state,
      builder: (context, viewState, _) {
        return switch (viewState.status) {
          LyricsLoadStatus.idle => _StatusView(
            icon: Icons.music_note_rounded,
            message: l10n.lyricsEmptyTrack,
          ),
          LyricsLoadStatus.loading => _StatusView(
            icon: null,
            message: l10n.lyricsLoading,
            loading: true,
          ),
          LyricsLoadStatus.networkDisabled => _StatusView(
            icon: Icons.cloud_off_rounded,
            message: l10n.lyricsNetworkDisabled,
          ),
          LyricsLoadStatus.error => _StatusView(
            icon: Icons.wifi_off_rounded,
            message: l10n.lyricsLoadFailed,
            actionLabel: l10n.lyricsRetry,
            onAction: widget.onRefresh,
          ),
          LyricsLoadStatus.notFound => _StatusView(
            icon: Icons.lyrics_outlined,
            message: l10n.lyricsNotFound,
            actionLabel: l10n.lyricsRetry,
            onAction: widget.onRefresh,
          ),
          LyricsLoadStatus.loaded => _buildLoaded(
            context,
            l10n,
            viewState.lyrics,
          ),
        };
      },
    );
  }

  Widget _buildLoaded(
    BuildContext context,
    AppLocalizations l10n,
    TrackLyrics? lyrics,
  ) {
    if (lyrics == null) {
      return _StatusView(
        icon: Icons.lyrics_outlined,
        message: l10n.lyricsNotFound,
        actionLabel: l10n.lyricsRetry,
        onAction: widget.onRefresh,
      );
    }
    if (lyrics.isInstrumental) {
      return _StatusView(
        icon: Icons.music_note_rounded,
        message: l10n.lyricsInstrumental,
        actionLabel: l10n.lyricsRefresh,
        onAction: widget.onRefresh,
      );
    }

    final horizontalPad = widget.compact ? SoneSpace.md : SoneSpace.sm;
    final footer = _LyricsFooter(
      source: lyrics.source,
      onRefresh: widget.onRefresh,
    );

    if (!lyrics.isSynced) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(
              horizontalPad,
              SoneSpace.xs,
              horizontalPad,
              SoneSpace.sm,
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: SonePalette.surface.withValues(alpha: 0.72),
                borderRadius: BorderRadius.circular(SoneRadius.control),
                border: Border.all(
                  color: SonePalette.border.withValues(alpha: 0.6),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: SoneSpace.md,
                  vertical: SoneSpace.sm,
                ),
                child: Text(l10n.lyricsUnsyncedNotice, style: SoneType.caption),
              ),
            ),
          ),
          Expanded(
            child: _EdgeFadedScroll(
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(
                  horizontalPad,
                  SoneSpace.md,
                  horizontalPad,
                  SoneSpace.xl,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SelectableText(
                      lyrics.plainText,
                      style: DefaultTextStyle.of(context).style.merge(
                        TextStyle(
                          fontSize: widget.compact ? 17 : 15,
                          height: 1.55,
                          fontWeight: FontWeight.w500,
                          color: SonePalette.foreground.withValues(alpha: 0.9),
                        ),
                      ),
                    ),
                    const SizedBox(height: SoneSpace.xl),
                    footer,
                  ],
                ),
              ),
            ),
          ),
        ],
      );
    }

    final lines = lyrics.syncedLines;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return Stack(
      children: [
        NotificationListener<ScrollNotification>(
          onNotification: (notification) {
            if (notification is ScrollStartNotification &&
                notification.dragDetails != null) {
              _onUserScrolled();
            } else if (notification is UserScrollNotification &&
                notification.direction != ScrollDirection.idle) {
              _onUserScrolled();
            }
            return false;
          },
          child: _EdgeFadedScroll(
            onHeightChanged: (height) {
              if ((height - _lastViewportHeight).abs() > 4) {
                _lastViewportHeight = height;
                if (!_manualOverride && _activeIndex >= 0) {
                  _scheduleScroll(_activeIndex, jump: true);
                }
              }
            },
            child: SingleChildScrollView(
              controller: _scrollController,
              padding: EdgeInsets.fromLTRB(
                horizontalPad,
                widget.compact ? SoneSpace.xxl : SoneSpace.lg,
                horizontalPad,
                widget.compact ? 96 : 64,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < lines.length; i++)
                    _KaraokeLineRow(
                      key: i < _lineKeys.length ? _lineKeys[i] : null,
                      line: lines[i],
                      active: i == _activeIndex,
                      past: _activeIndex >= 0 && i < _activeIndex,
                      compact: widget.compact,
                      canSeek: widget.canSeek,
                      onTap: widget.canSeek
                          ? () {
                              _manualOverride = false;
                              _resumeTimer?.cancel();
                              widget.onSeek(lines[i].timestamp);
                              setState(() => _activeIndex = i);
                              _scheduleScroll(i);
                            }
                          : null,
                    ),
                  const SizedBox(height: SoneSpace.lg),
                  footer,
                ],
              ),
            ),
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: SoneSpace.md,
          child: Center(
            child: IgnorePointer(
              ignoring: !_manualOverride,
              child: AnimatedOpacity(
                opacity: _manualOverride ? 1 : 0,
                duration: reduceMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 160),
                child: _ResyncPill(
                  key: const ValueKey('lyrics-resync-pill'),
                  label: l10n.lyricsResync,
                  onPressed: _resumeAutoScroll,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

final class _KaraokeLineRow extends StatelessWidget {
  const _KaraokeLineRow({
    required this.line,
    required this.active,
    required this.past,
    required this.compact,
    required this.canSeek,
    required this.onTap,
    super.key,
  });

  final LrcLine line;
  final bool active;
  final bool past;
  final bool compact;
  final bool canSeek;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final accent = SonePalette.of(context);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final duration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 120);

    if (line.isPause) {
      return Padding(
        padding: EdgeInsets.symmetric(
          horizontal: SoneSpace.sm,
          vertical: compact ? SoneSpace.sm : SoneSpace.xs + 2,
        ),
        child: AnimatedOpacity(
          duration: duration,
          opacity: active ? 0.95 : 0.28,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 6,
            children: [
              for (var i = 0; i < 3; i++)
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: active ? accent.accent : SonePalette.dim,
                  ),
                ),
            ],
          ),
        ),
      );
    }

    final textColor = active
        ? SonePalette.foreground
        : past
        ? SonePalette.foreground.withValues(alpha: 0.44)
        : SonePalette.muted.withValues(alpha: 0.68);
    final fontSize = compact ? 20.0 : 15.5;
    final style = DefaultTextStyle.of(context).style.merge(
      TextStyle(
        fontSize: fontSize,
        height: 1.38,
        letterSpacing: -0.25,
        fontWeight: active ? FontWeight.w700 : FontWeight.w500,
        color: textColor,
      ),
    );

    return Padding(
      padding: EdgeInsets.symmetric(vertical: compact ? 3 : 2),
      child: Semantics(
        button: canSeek,
        selected: active,
        label: line.text,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(SoneRadius.control),
            hoverColor: SonePalette.hover.withValues(alpha: 0.45),
            splashColor: accent.accent.withValues(alpha: 0.12),
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: SoneSpace.sm,
                vertical: compact ? SoneSpace.xs + 2 : SoneSpace.xs,
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: SoneSpace.sm,
                children: [
                  AnimatedContainer(
                    duration: duration,
                    curve: Curves.easeOutCubic,
                    width: 3,
                    height: active ? (fontSize * 1.25) : 0,
                    margin: EdgeInsets.only(top: active ? 3 : 0),
                    decoration: BoxDecoration(
                      color: active ? accent.accent : Colors.transparent,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  Expanded(
                    child: AnimatedScale(
                      scale: !reduceMotion && active ? 1.02 : 1.0,
                      alignment: AlignmentDirectional.centerStart.resolve(
                        Directionality.of(context),
                      ),
                      duration: duration,
                      curve: Curves.easeOutCubic,
                      child: AnimatedDefaultTextStyle(
                        duration: duration,
                        curve: Curves.easeOutCubic,
                        style: style,
                        child: Text(line.text),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

final class _ResyncPill extends StatelessWidget {
  const _ResyncPill({required this.label, required this.onPressed, super.key});

  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final accent = SonePalette.of(context);
    return SoneTapCard(
      onTap: onPressed,
      color: SonePalette.elevated,
      radius: 20,
      border: Border.all(color: SonePalette.border),
      shadows: [
        BoxShadow(
          color: Colors.black.withValues(alpha: 0.35),
          blurRadius: 12,
          offset: const Offset(0, 4),
        ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: SoneSpace.md,
          vertical: SoneSpace.sm,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [
            Icon(
              Icons.vertical_align_center_rounded,
              size: 16,
              color: accent.accent,
            ),
            Text(
              label,
              style: SoneType.caption.copyWith(
                color: SonePalette.foreground,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

final class _LyricsFooter extends StatelessWidget {
  const _LyricsFooter({required this.source, required this.onRefresh});

  final LyricsSource source;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final label = switch (source) {
      LyricsSource.sidecar => l10n.lyricsSourceSidecar,
      LyricsSource.lrclib => l10n.lyricsSourceLrclib,
      LyricsSource.demo => l10n.lyricsSourceDemo,
    };
    return Row(
      children: [
        Text(label, style: SoneType.caption.copyWith(color: SonePalette.dim)),
        const Spacer(),
        SoneIconButton(
          icon: Icons.refresh_rounded,
          tooltip: l10n.lyricsRefresh,
          onPressed: onRefresh,
          size: 32,
          iconSize: 16,
        ),
      ],
    );
  }
}

final class _StatusView extends StatelessWidget {
  const _StatusView({
    required this.icon,
    required this.message,
    this.loading = false,
    this.actionLabel,
    this.onAction,
  });

  final IconData? icon;
  final String message;
  final bool loading;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(SoneSpace.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (loading)
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2.2),
              )
            else if (icon != null)
              Icon(icon, size: 32, color: SonePalette.dim),
            const SizedBox(height: SoneSpace.md),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 260),
              child: Text(
                message,
                textAlign: TextAlign.center,
                style: SoneType.metadata,
              ),
            ),
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: SoneSpace.md),
              OutlinedButton.icon(
                onPressed: onAction,
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: Text(actionLabel!),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

final class _EdgeFadedScroll extends StatelessWidget {
  const _EdgeFadedScroll({required this.child, this.onHeightChanged});

  final Widget child;
  final ValueChanged<double>? onHeightChanged;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final height = math.max(1.0, constraints.maxHeight);
        onHeightChanged?.call(height);
        final topStop = (20.0 / height).clamp(0.0, 0.25);
        final bottomStop = (1.0 - (28.0 / height)).clamp(0.75, 1.0);
        return ShaderMask(
          blendMode: BlendMode.dstIn,
          shaderCallback: (bounds) => LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: const [
              Color(0x00FFFFFF),
              Color(0xFFFFFFFF),
              Color(0xFFFFFFFF),
              Color(0x00FFFFFF),
            ],
            stops: [0.0, topStop, bottomStop, 1.0],
          ).createShader(bounds),
          child: child,
        );
      },
    );
  }
}
