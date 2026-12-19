import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import '../equalizer.dart';
import '../playback.dart' as playback show RepeatMode;
import 'artwork.dart';
import 'components.dart';
import 'design.dart';
import 'equalizer_sheet.dart';
import 'sleep_timer_sheet.dart';
import 'lyrics_view.dart';
import 'model.dart';
import 'track_editor_sheet.dart';

enum NowPlayingPanelTab { queue, lyrics }

String _displayTitle(AppLocalizations l10n, ShellTrack track) =>
    track.title.isEmpty ? l10n.untitledTrack : track.title;

final class DesktopPlayerBar extends StatelessWidget {
  const DesktopPlayerBar({
    required this.model,
    required this.onShowQueue,
    required this.queueVisible,
    this.panelTab = NowPlayingPanelTab.queue,
    this.onShowLyrics,
    super.key,
  });

  final ShellController model;
  final VoidCallback onShowQueue;
  final bool queueVisible;
  final NowPlayingPanelTab panelTab;
  final VoidCallback? onShowLyrics;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final track = model.current;
    return SoneSurface(
      clipBehavior: Clip.none,
      child: SizedBox(
        height: 84,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: SoneSpace.lg),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final wide = constraints.maxWidth >= 740;
              final centerWidth = (constraints.maxWidth * 0.48)
                  .clamp(240.0, 520.0)
                  .toDouble();
              return Row(
                spacing: SoneSpace.md,
                children: [
                  Expanded(
                    child: Row(
                      spacing: SoneSpace.sm,
                      children: [
                        TrackArtwork(
                          artwork: track?.artwork,
                          localPath: track?.localPath,
                          title: track?.title ?? '',
                          artist: track?.artist ?? '',
                          album: track?.album ?? '',
                          size: 48,
                          priority: true,
                          precacheHiRes: true,
                          crossfade: true,
                        ),
                        Expanded(
                          child: _TrackLabels(track: track, playback: model),
                        ),
                        if (track != null && wide)
                          _FavoriteButton(model: model),
                      ],
                    ),
                  ),
                  SizedBox(
                    width: centerWidth,
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        _Transport(model: model, desktop: true),
                        _SeekBar(model: model, desktop: true),
                      ],
                    ),
                  ),
                  Expanded(
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      spacing: SoneSpace.xs,
                      children: [
                        if (constraints.maxWidth >= 860) ...[
                          ValueListenableBuilder<EqualizerPrefs>(
                            valueListenable: model.equalizer,
                            builder: (context, eq, _) => SoneIconButton(
                              key: const ValueKey('desktop-eq-button'),
                              icon: Icons.equalizer_rounded,
                              tooltip: l10n.equalizerTitle,
                              selected: eq.enabled,
                              onPressed: () =>
                                  unawaited(showEqualizerSheet(context, model)),
                              size: 36,
                            ),
                          ),
                          ListenableBuilder(
                            listenable: Listenable.merge([
                              model.sleepTimerRemaining,
                              model.sleepTimerEndOfTrack,
                            ]),
                            builder: (context, _) {
                              final active = model.hasSleepTimer;
                              return SoneIconButton(
                                key: const ValueKey(
                                  'desktop-sleep-timer-button',
                                ),
                                icon: active
                                    ? Icons.bedtime_rounded
                                    : Icons.bedtime_outlined,
                                tooltip: l10n.sleepTimerTitle,
                                selected: active,
                                onPressed: () => unawaited(
                                  showSleepTimerSheet(context, model),
                                ),
                                size: 36,
                              );
                            },
                          ),
                          if (onShowLyrics != null)
                            SoneIconButton(
                              key: const ValueKey('desktop-lyrics-button'),
                              icon: Icons.lyrics_outlined,
                              tooltip:
                                  queueVisible &&
                                      panelTab == NowPlayingPanelTab.lyrics
                                  ? l10n.lyricsHide
                                  : l10n.lyricsShow,
                              selected:
                                  queueVisible &&
                                  panelTab == NowPlayingPanelTab.lyrics,
                              onPressed: onShowLyrics,
                              size: 36,
                            ),
                        ] else
                          PopupMenuButton<String>(
                            key: const ValueKey('desktop-player-more-button'),
                            icon: Icon(
                              Icons.more_horiz_rounded,
                              size: 20,
                              color:
                                  model.equalizer.value.enabled ||
                                      model.hasSleepTimer
                                  ? SonePalette.of(context).accent
                                  : SonePalette.muted,
                            ),
                            tooltip: MaterialLocalizations.of(
                              context,
                            ).showMenuTooltip,
                            color: SonePalette.elevated,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(
                                SoneRadius.panel,
                              ),
                              side: BorderSide(color: SonePalette.cardBorder),
                            ),
                            onSelected: (value) {
                              if (value == 'eq') {
                                unawaited(showEqualizerSheet(context, model));
                              } else if (value == 'sleep') {
                                unawaited(showSleepTimerSheet(context, model));
                              } else if (value == 'lyrics') {
                                onShowLyrics?.call();
                              }
                            },
                            itemBuilder: (context) => [
                              PopupMenuItem(
                                value: 'eq',
                                child: ListTile(
                                  dense: true,
                                  contentPadding: EdgeInsets.zero,
                                  leading: const Icon(
                                    Icons.equalizer_rounded,
                                    size: 18,
                                  ),
                                  title: Text(l10n.equalizerTitle),
                                ),
                              ),
                              PopupMenuItem(
                                value: 'sleep',
                                child: ListTile(
                                  dense: true,
                                  contentPadding: EdgeInsets.zero,
                                  leading: const Icon(
                                    Icons.bedtime_outlined,
                                    size: 18,
                                  ),
                                  title: Text(l10n.sleepTimerTitle),
                                ),
                              ),
                              if (onShowLyrics != null)
                                PopupMenuItem(
                                  value: 'lyrics',
                                  child: ListTile(
                                    dense: true,
                                    contentPadding: EdgeInsets.zero,
                                    leading: const Icon(
                                      Icons.lyrics_outlined,
                                      size: 18,
                                    ),
                                    title: Text(l10n.lyricsShow),
                                  ),
                                ),
                            ],
                          ),
                        SoneIconButton(
                          icon: Icons.queue_music_rounded,
                          tooltip:
                              queueVisible &&
                                  panelTab == NowPlayingPanelTab.queue
                              ? l10n.hideQueue
                              : l10n.showQueue,
                          selected:
                              queueVisible &&
                              panelTab == NowPlayingPanelTab.queue,
                          onPressed: onShowQueue,
                          size: 36,
                        ),
                        if (constraints.maxWidth >= 1140)
                          ConstrainedBox(
                            constraints: const BoxConstraints(
                              minWidth: 96,
                              maxWidth: 126,
                            ),
                            child: _Volume(model: model),
                          )
                        else
                          _CompactVolumeButton(model: model),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

final class NowPlayingPanel extends StatelessWidget {
  const NowPlayingPanel({
    required this.model,
    this.tab = NowPlayingPanelTab.queue,
    this.onTabChanged,
    this.onClose,
    super.key,
  });

  final ShellController model;
  final NowPlayingPanelTab tab;
  final ValueChanged<NowPlayingPanelTab>? onTabChanged;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final track = model.current;
    final showLyrics = tab == NowPlayingPanelTab.lyrics;
    return SoneSurface(
      child: Column(
        children: [
          _PanelHeading(
            title: showLyrics ? l10n.lyricsTitle : l10n.nowPlaying,
            onClose: onClose,
          ),
          if (onTabChanged != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                SoneSpace.lg,
                0,
                SoneSpace.lg,
                SoneSpace.sm,
              ),
              child: SoneSegmentedTabs<NowPlayingPanelTab>(
                options: [
                  (
                    value: NowPlayingPanelTab.queue,
                    label: l10n.lyricsTabQueue,
                    key: const ValueKey('panel-tab-queue'),
                  ),
                  (
                    value: NowPlayingPanelTab.lyrics,
                    label: l10n.lyricsTabLyrics,
                    key: const ValueKey('panel-tab-lyrics'),
                  ),
                ],
                selected: tab,
                onSelect: onTabChanged!,
              ),
            ),
          if (showLyrics) ...[
            if (track != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  SoneSpace.lg,
                  SoneSpace.xs,
                  SoneSpace.md,
                  SoneSpace.sm,
                ),
                child: Row(
                  spacing: SoneSpace.sm,
                  children: [
                    TrackArtwork(
                      artwork: track.artwork,
                      localPath: track.localPath,
                      title: track.title,
                      artist: track.artist,
                      album: track.album,
                      size: 40,
                      radius: SoneRadius.artwork,
                      priority: true,
                      crossfade: true,
                    ),
                    Expanded(
                      child: _TrackLabels(
                        track: track,
                        playback: model,
                        titleSize: 13.5,
                        subtitleSize: 11.5,
                        marquee: true,
                        fadeColor: SonePalette.surface,
                      ),
                    ),
                    _FavoriteButton(model: model, size: 34),
                  ],
                ),
              ),
            const Divider(height: 1),
            Expanded(
              child: LyricsView(
                state: model.lyrics,
                position: model.position,
                canSeek: model.canSeek,
                onSeek: model.seek,
                onRefresh: model.refreshLyrics,
                isPlaying: model.isPlaying,
              ),
            ),
          ] else
            Expanded(
              child: CustomScrollView(
                primary: false,
                slivers: [
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(
                      SoneSpace.lg,
                      0,
                      SoneSpace.lg,
                      SoneSpace.sm,
                    ),
                    sliver: SliverToBoxAdapter(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          TrackArtwork(
                            artwork: track?.artwork,
                            localPath: track?.localPath,
                            title: track?.title ?? '',
                            artist: track?.artist ?? '',
                            album: track?.album ?? '',
                            radius: SoneRadius.control,
                            priority: true,
                            crossfade: true,
                          ),
                          const SizedBox(height: SoneSpace.md),
                          Row(
                            children: [
                              Expanded(
                                child: _TrackLabels(
                                  track: track,
                                  playback: model,
                                  titleSize: 20,
                                  subtitleSize: 13,
                                  marquee: true,
                                  fadeColor: SonePalette.surface,
                                ),
                              ),
                              _FavoriteButton(model: model),
                            ],
                          ),
                          _SeekBar(model: model, desktop: true),
                          const SizedBox(height: SoneSpace.lg),
                          const Divider(height: 1),
                          Padding(
                            padding: const EdgeInsets.only(top: SoneSpace.lg),
                            child: Text(l10n.upNext, style: SoneType.title),
                          ),
                        ],
                      ),
                    ),
                  ),
                  _QueueSliver(model: model),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Slides the floating mini player up from below the bottom edge without an
/// opacity layer, keeping the card's shadow and artwork cheap to composite.
final class MiniPlayerReveal extends StatelessWidget {
  const MiniPlayerReveal({
    required this.visible,
    required this.child,
    super.key,
  });

  final bool visible;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final duration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 240);
    return IgnorePointer(
      ignoring: !visible,
      child: AnimatedSwitcher(
        duration: duration,
        switchInCurve: reduceMotion ? Curves.linear : Curves.easeOutCubic,
        switchOutCurve: reduceMotion ? Curves.linear : Curves.easeInCubic,
        layoutBuilder: (currentChild, previousChildren) => Stack(
          alignment: Alignment.bottomCenter,
          children: [...previousChildren, ?currentChild],
        ),
        transitionBuilder: (widget, animation) => SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(0, 1.15),
            end: Offset.zero,
          ).animate(animation),
          child: widget,
        ),
        child: visible ? child : const SizedBox.shrink(),
      ),
    );
  }
}

final class MiniPlayer extends StatefulWidget {
  const MiniPlayer({required this.model, required this.onOpen, super.key});

  final ShellController model;
  final VoidCallback onOpen;

  @override
  State<MiniPlayer> createState() => _MiniPlayerState();
}

final class _MiniPlayerState extends State<MiniPlayer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _snap;
  double _dragOffset = 0;
  double _snapFrom = 0;
  bool _active = true;
  bool _reduceMotion = false;

  @override
  void initState() {
    super.initState();
    _snap =
        AnimationController(
          vsync: this,
          duration: SoneSwipeDismissMotion.snapDuration,
        )..addListener(() {
          setState(() {
            _dragOffset =
                _snapFrom * (1 - Curves.easeOutCubic.transform(_snap.value));
          });
        });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.disableAnimationsOf(context);
  }

  @override
  void deactivate() {
    _active = false;
    _snap.stop();
    _dragOffset = 0;
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    _active = true;
  }

  @override
  void dispose() {
    _snap.dispose();
    super.dispose();
  }

  void _snapBack() {
    if (!_active || _dragOffset == 0) return;
    if (_reduceMotion) {
      setState(() => _dragOffset = 0);
    } else if (_dragOffset > 0) {
      _snapFrom = _dragOffset;
      _snap.forward(from: 0);
    }
  }

  void _endSwipe(DragEndDetails details) {
    if (_dragOffset == 0) return;
    // Once the card has travelled its own height it sits behind the navigation
    // bar, so releasing there finishes the dismissal even without a flick.
    final hiddenByBar = context.size?.height ?? 0;
    if (_dragOffset >= hiddenByBar ||
        SoneSwipeDismissMotion.shouldDismiss(
          _dragOffset,
          details.velocity.pixelsPerSecond.dy,
          MediaQuery.sizeOf(context).height,
        )) {
      widget.model.dismissMiniPlayer();
    } else {
      _snapBack();
    }
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    final l10n = AppLocalizations.of(context);
    final track = model.current;
    final ambientMode = AmbientBackdropScope.of(context);
    final miniAmbient = AmbientBackdropScope.prefsOf(
      context,
    ).activeInMiniPlayer;
    final cardContent = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            SoneSpace.sm,
            SoneSpace.sm,
            SoneSpace.xs,
            0,
          ),
          child: Row(
            children: [
              Expanded(
                child: Row(
                  spacing: SoneSpace.sm,
                  children: [
                    TrackArtwork(
                      artwork: track?.artwork,
                      localPath: track?.localPath,
                      title: track?.title ?? '',
                      artist: track?.artist ?? '',
                      album: track?.album ?? '',
                      size: 42,
                      priority: true,
                      precacheHiRes: true,
                      crossfade: true,
                    ),
                    Expanded(
                      child: _TrackLabels(
                        track: track,
                        playback: model,
                        marquee: true,
                        fadeColor: SonePalette.elevated,
                      ),
                    ),
                  ],
                ),
              ),
              _PlayPauseButton(model: model),
              SoneIconButton(
                icon: Icons.skip_next_rounded,
                tooltip: l10n.nextTrack,
                onPressed: model.canNext ? model.next : null,
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            SoneSpace.sm,
            0,
            SoneSpace.sm,
            SoneSpace.xs,
          ),
          child: _SeekBar(model: model, desktop: true, compact: true),
        ),
      ],
    );
    return SoneKeyboardVisibility(
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onVerticalDragStart: (_) => _snap.stop(),
        onVerticalDragUpdate: (details) {
          setState(() {
            _dragOffset = math.max(0.0, _dragOffset + details.delta.dy);
          });
        },
        onVerticalDragEnd: _endSwipe,
        onVerticalDragCancel: _snapBack,
        child: Transform.translate(
          offset: Offset(0, _dragOffset),
          child: Semantics(
            button: true,
            hint: l10n.openPlayer,
            onDismiss: model.dismissMiniPlayer,
            child: SoneTapCard(
              onTap: widget.onOpen,
              color: ambientMode == AmbientBackdropMode.fullScreen
                  ? SonePalette.elevated.withValues(alpha: 0.78)
                  : SonePalette.elevated,
              radius: SoneRadius.panel + 2,
              pressedScale: 0.982,
              immediatePress: true,
              border: Border.all(color: SonePalette.border),
              shadows: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.42),
                  blurRadius: 20,
                  offset: const Offset(0, 6),
                ),
              ],
              child: miniAmbient
                  ? Stack(
                      children: [
                        Positioned.fill(
                          child: SoneAmbientBackdrop(
                            placement: AmbientBackdropPlacement.miniPlayer,
                            enabled: miniAmbient,
                            demo: model.demo,
                            artwork: track?.artwork,
                            localPath: track?.localPath,
                            title: track?.title ?? '',
                            artist: track?.artist ?? '',
                            album: track?.album ?? '',
                          ),
                        ),
                        cardContent,
                      ],
                    )
                  : cardContent,
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> openNowPlayingSheet(BuildContext context, ShellController model) =>
    openSoneSheetRoute<void>(context, (_) => NowPlayingPage(model: model));

final class NowPlayingPage extends StatefulWidget {
  const NowPlayingPage({required this.model, super.key});

  final ShellController model;

  @override
  State<NowPlayingPage> createState() => _NowPlayingPageState();
}

final class _NowPlayingPageState extends State<NowPlayingPage>
    with SingleTickerProviderStateMixin {
  final _scrollController = ScrollController();
  final _lyricsViewKey = GlobalKey();
  late final AnimationController _cubeController;
  double _dragStartValue = 0;
  bool _dragging = false;

  @override
  void initState() {
    super.initState();
    _cubeController = AnimationController.unbounded(vsync: this, value: 0);
  }

  @override
  void dispose() {
    _cubeController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _normalizePhaseIfIdle() {
    if (!mounted || _dragging || _cubeController.isAnimating) return;
    final rounded = _cubeController.value.round();
    final canonical = rounded.isOdd ? 1.0 : 0.0;
    if (_cubeController.value != canonical) {
      _cubeController.value = canonical;
    }
  }

  void _animateToPhase(double target) {
    if (MediaQuery.disableAnimationsOf(context)) {
      _cubeController.value = target;
      _normalizePhaseIfIdle();
      return;
    }
    _cubeController
        .animateTo(
          target,
          duration: const Duration(milliseconds: 380),
          curve: Curves.easeOutCubic,
        )
        .whenCompleteOrCancel(_normalizePhaseIfIdle);
  }

  void _animateCubeTo(bool showLyrics) {
    final currentRounded = _cubeController.value.round();
    if (currentRounded.isOdd == showLyrics) {
      _animateToPhase(currentRounded.toDouble());
      return;
    }
    final target = showLyrics ? currentRounded + 1.0 : currentRounded - 1.0;
    _animateToPhase(target);
  }

  void _onHorizontalDragStart(DragStartDetails details) {
    _dragging = true;
    _cubeController.stop();
    _dragStartValue = _cubeController.value;
  }

  void _onHorizontalDragUpdate(DragUpdateDetails details, double stageWidth) {
    if (stageWidth <= 0) return;
    final next = (_cubeController.value - details.delta.dx / stageWidth).clamp(
      _dragStartValue - 1.0,
      _dragStartValue + 1.0,
    );
    _cubeController.value = next;
  }

  void _onHorizontalDragEnd(DragEndDetails details) {
    _dragging = false;
    final vx = details.velocity.pixelsPerSecond.dx;
    final value = _cubeController.value;
    final double target;
    if (vx < -280) {
      target = (value + 0.0001).ceilToDouble();
    } else if (vx > 280) {
      target = (value - 0.0001).floorToDouble();
    } else {
      target = value.roundToDouble();
    }
    _animateToPhase(target.clamp(_dragStartValue - 1.0, _dragStartValue + 1.0));
  }

  void _onHorizontalDragCancel() {
    _dragging = false;
    _animateToPhase(_cubeController.value.roundToDouble());
  }

  void _showQueue(BuildContext context) {
    final model = widget.model;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: SonePalette.surface,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (context) => FractionallySizedBox(
        heightFactor: 0.72,
        child: SafeArea(
          top: false,
          child: Column(
            children: [
              _PanelHeading(
                title: AppLocalizations.of(context).queue,
                onClose: () => Navigator.pop(context),
              ),
              Expanded(
                child: ListenableBuilder(
                  listenable: model,
                  builder: (context, _) => CustomScrollView(
                    primary: false,
                    slivers: [_QueueSliver(model: model, touch: true)],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  double _coverLabelsReserve(BuildContext context) {
    final textScaler = MediaQuery.textScalerOf(context);
    final hasError = widget.model.hasPlaybackError;
    final titleLines = widget.model.current == null && hasError ? 2 : 1;
    final subtitleLines = hasError && widget.model.current != null ? 2 : 1;
    final titleHeight = textScaler.scale(24) * 1.18 * titleLines;
    final subtitleHeight = textScaler.scale(14) * 1.18 * subtitleLines;
    final labelsHeight = math.max(
      48.0,
      titleHeight + SoneSpace.xs + subtitleHeight,
    );
    return SoneSpace.sm + SoneSpace.md + labelsHeight + 2.0;
  }

  Widget _buildCoverFace(
    BuildContext context,
    ShellTrack? track, {
    bool compact = false,
  }) {
    final l10n = AppLocalizations.of(context);
    final model = widget.model;
    if (compact) {
      return Center(
        child: Row(
          spacing: SoneSpace.md,
          children: [
            TrackArtwork(
              artwork: track?.artwork,
              localPath: track?.localPath,
              title: track?.title ?? '',
              artist: track?.artist ?? '',
              album: track?.album ?? '',
              size: 56,
              radius: SoneRadius.artwork,
              priority: true,
              crossfade: true,
            ),
            Expanded(
              child: _TrackLabels(
                track: track,
                playback: model,
                titleSize: 17,
                subtitleSize: 12,
                marquee: true,
                fadeColor: SonePalette.background,
              ),
            ),
            if (track != null && model.canEditTrack(track))
              SoneIconButton(
                icon: Icons.edit_outlined,
                tooltip: l10n.editTrack,
                onPressed: () =>
                    unawaited(showTrackEditor(context, model, track)),
                size: 40,
                iconSize: 18,
              ),
            _FavoriteButton(model: model, size: 42),
          ],
        ),
      );
    }
    final labelsReserve = _coverLabelsReserve(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxEdge = math.min(
          constraints.maxWidth,
          math.max(96.0, constraints.maxHeight - labelsReserve),
        );
        final content = Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Center(
              child: SizedBox.square(
                dimension: maxEdge,
                child: TrackArtwork(
                  artwork: track?.artwork,
                  localPath: track?.localPath,
                  title: track?.title ?? '',
                  artist: track?.artist ?? '',
                  album: track?.album ?? '',
                  radius: SoneRadius.panel,
                  priority: true,
                  crossfade: true,
                ),
              ),
            ),
            const SizedBox(height: SoneSpace.md),
            Row(
              children: [
                Expanded(
                  child: _TrackLabels(
                    track: track,
                    playback: model,
                    titleSize: 24,
                    subtitleSize: 14,
                    marquee: true,
                    fadeColor: SonePalette.background,
                  ),
                ),
                if (track != null && model.canEditTrack(track))
                  SoneIconButton(
                    icon: Icons.edit_outlined,
                    tooltip: l10n.editTrack,
                    onPressed: () =>
                        unawaited(showTrackEditor(context, model, track)),
                    size: 44,
                    iconSize: 20,
                  ),
                _FavoriteButton(model: model, size: 48),
              ],
            ),
          ],
        );
        if (constraints.maxHeight < maxEdge + labelsReserve - 1) {
          return SingleChildScrollView(
            physics: const ClampingScrollPhysics(),
            child: content,
          );
        }
        return Align(
          alignment: Alignment.topCenter,
          child: Padding(
            padding: const EdgeInsets.only(top: SoneSpace.sm),
            child: content,
          ),
        );
      },
    );
  }

  Widget _buildLyricsFace(BuildContext context, ShellTrack? track) {
    final model = widget.model;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (track != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: SoneSpace.xs),
            child: Row(
              spacing: SoneSpace.sm,
              children: [
                TrackArtwork(
                  artwork: track.artwork,
                  localPath: track.localPath,
                  title: track.title,
                  artist: track.artist,
                  album: track.album,
                  size: 44,
                  radius: SoneRadius.artwork,
                  priority: true,
                  crossfade: true,
                ),
                Expanded(
                  child: _TrackLabels(
                    track: track,
                    playback: model,
                    titleSize: 16,
                    subtitleSize: 13,
                    marquee: true,
                    fadeColor: SonePalette.background,
                  ),
                ),
                _FavoriteButton(model: model, size: 42),
              ],
            ),
          ),
        Expanded(
          child: LyricsView(
            key: _lyricsViewKey,
            state: model.lyrics,
            position: model.position,
            canSeek: model.canSeek,
            onSeek: model.seek,
            onRefresh: model.refreshLyrics,
            isPlaying: model.isPlaying,
            compact: true,
          ),
        ),
      ],
    );
  }

  Widget _buildBottomCards(
    BuildContext context,
    ShellTrack? upcoming, {
    bool compact = false,
  }) {
    final l10n = AppLocalizations.of(context);
    final model = widget.model;
    final palette = SonePalette.of(context);

    Widget buildIcon({
      Key? key,
      required IconData icon,
      required String tooltip,
      required bool active,
      required VoidCallback onTap,
      String? badgeText,
    }) {
      final fg = active ? palette.accent : SonePalette.muted;
      return Expanded(
        child: Center(
          child: Tooltip(
            message: tooltip,
            child: InkWell(
              key: key,
              borderRadius: BorderRadius.circular(SoneRadius.pill),
              onTap: onTap,
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: SoneSpace.md,
                  vertical: compact ? SoneSpace.xs : SoneSpace.sm,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, size: compact ? 20 : 22, color: fg),
                    ConstrainedBox(
                      constraints: BoxConstraints(minHeight: compact ? 10 : 14),
                      child: badgeText == null
                          ? null
                          : Text(
                              badgeText,
                              style: SoneType.caption.copyWith(
                                color: fg,
                                fontSize: 10.5,
                                height: 1.2,
                                fontWeight: FontWeight.w600,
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

    return Padding(
      padding: EdgeInsets.only(top: compact ? 0 : SoneSpace.xs),
      child: Row(
        children: [
          ListenableBuilder(
            listenable: Listenable.merge([
              model.sleepTimerRemaining,
              model.sleepTimerEndOfTrack,
            ]),
            builder: (context, _) {
              final remaining = model.sleepTimerRemaining.value;
              final endOfTrack = model.sleepTimerEndOfTrack.value;
              final active = remaining != null || endOfTrack;
              return buildIcon(
                key: const ValueKey('phone-sleep-timer-button'),
                icon: active ? Icons.bedtime_rounded : Icons.bedtime_outlined,
                tooltip: l10n.sleepTimerTitle,
                active: active,
                badgeText: remaining != null
                    ? formatSleepRemaining(remaining)
                    : null,
                onTap: () => unawaited(showSleepTimerSheet(context, model)),
              );
            },
          ),
          ValueListenableBuilder<EqualizerPrefs>(
            valueListenable: model.equalizer,
            builder: (context, eq, _) => buildIcon(
              key: const ValueKey('phone-eq-button'),
              icon: Icons.equalizer_rounded,
              tooltip: l10n.equalizerTitle,
              active: eq.enabled,
              onTap: () => unawaited(showEqualizerSheet(context, model)),
            ),
          ),
          buildIcon(
            icon: Icons.queue_music_rounded,
            tooltip: l10n.queue,
            active: false,
            onTap: () => _showQueue(context),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final model = widget.model;
    final showPlayerAmbient = AmbientBackdropScope.prefsOf(
      context,
    ).activeInPlayer;
    final safeTop = MediaQuery.paddingOf(context).top;
    final textScaler = MediaQuery.textScalerOf(context);
    final headerHeight =
        SoneSpace.sm +
        4.0 +
        SoneSpace.sm +
        textScaler.scale(15) * 1.35 +
        (model.demo ? textScaler.scale(11) * 1.35 : 0.0) +
        SoneSpace.xs;

    return SoneSwipeDismissSheet(
      scrollController: _scrollController,
      title: l10n.nowPlaying,
      subtitle: model.demo ? l10n.demoSilent : null,
      backdrop: !showPlayerAmbient
          ? null
          : LayoutBuilder(
              builder: (context, constraints) {
                final artworkEdge = math.min(
                  420.0,
                  math.max(0.0, constraints.maxWidth - 2 * SoneSpace.xl),
                );
                final glowSize = artworkEdge * 2.1;
                return AnimatedBuilder(
                  animation: _cubeController,
                  builder: (context, child) {
                    final centerY =
                        safeTop +
                        headerHeight +
                        SoneSpace.xl +
                        artworkEdge * 0.48;
                    return Stack(
                      fit: StackFit.expand,
                      children: [
                        Positioned(
                          left: (constraints.maxWidth - glowSize) / 2,
                          top: centerY - glowSize / 2,
                          width: glowSize,
                          height: glowSize,
                          child: child!,
                        ),
                      ],
                    );
                  },
                  child: ListenableBuilder(
                    listenable: model,
                    builder: (context, _) {
                      final track = model.current;
                      return SoneAmbientBackdrop(
                        placement: AmbientBackdropPlacement.playerCentered,
                        enabled: showPlayerAmbient,
                        demo: model.demo,
                        artwork: track?.artwork,
                        localPath: track?.localPath,
                        title: track?.title ?? '',
                        artist: track?.artist ?? '',
                        album: track?.album ?? '',
                      );
                    },
                  ),
                );
              },
            ),
      child: AnimatedBuilder(
        animation: _cubeController,
        builder: (context, _) {
          final phase = _cubeController.value;
          final base = phase.floor();
          final frac = phase - base;
          final lyricsBlend = base.isEven ? frac : (1.0 - frac);
          final showLyrics = lyricsBlend >= 0.5;
          final cardsFactor =
              (1.0 - Curves.easeInOutCubic.transform(lyricsBlend)).clamp(
                0.0,
                1.0,
              );
          final cardsOpacity = (1.0 - lyricsBlend * 1.75).clamp(0.0, 1.0);
          return Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  SoneSpace.xl,
                  SoneSpace.xs,
                  SoneSpace.xl,
                  SoneSpace.xs,
                ),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 280),
                    child: SoneTextTabs<bool>(
                      compact: false,
                      expanded: true,
                      prominent: true,
                      options: [
                        (
                          value: false,
                          label: l10n.lyricsTabCover,
                          key: const ValueKey('phone-cover-tab'),
                        ),
                        (
                          value: true,
                          label: l10n.lyricsTabLyrics,
                          key: const ValueKey('phone-lyrics-tab'),
                        ),
                      ],
                      selected: showLyrics,
                      onSelect: _animateCubeTo,
                    ),
                  ),
                ),
              ),
              Expanded(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    SoneSpace.xl,
                    SoneSpace.xs,
                    SoneSpace.xl,
                    MediaQuery.sizeOf(context).height < 480
                        ? SoneSpace.sm
                        : SoneSpace.lg,
                  ),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 420),
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final stageWidth = math.max(
                            1.0,
                            constraints.maxWidth,
                          );
                          return ListenableBuilder(
                            listenable: model,
                            builder: (context, _) {
                              final track = model.current;
                              final upcoming = model.upcoming.firstOrNull;
                              final shortWindow = constraints.maxHeight < 340;
                              final labelsReserve = _coverLabelsReserve(
                                context,
                              );
                              final badgeHeight = math.max(
                                shortWindow ? 10.0 : 14.0,
                                textScaler.scale(10.5) * 1.25,
                              );
                              final cardsHeight =
                                  (shortWindow ? 0.0 : SoneSpace.xs) +
                                  (shortWindow ? SoneSpace.xs : SoneSpace.sm) *
                                      2 +
                                  (shortWindow ? 20.0 : 22.0) +
                                  badgeHeight;
                              final fixedControlsHeight =
                                  (shortWindow ? SoneSpace.xs : SoneSpace.sm) +
                                  math.max(
                                    shortWindow ? 18.0 : 36.0,
                                    textScaler.scale(12.0) * 1.25,
                                  ) +
                                  (shortWindow ? SoneSpace.xs : SoneSpace.md) +
                                  (shortWindow ? 46.0 : 64.0);
                              final controlsHeight =
                                  fixedControlsHeight + cardsHeight;
                              final bottomReserve = controlsHeight + 8.0;
                              final coverMaxEdge = math.max(
                                96.0,
                                math.min(
                                  constraints.maxWidth,
                                  constraints.maxHeight -
                                      labelsReserve -
                                      bottomReserve,
                                ),
                              );
                              final compactCoverHeight = math.max(
                                60.0,
                                textScaler.scale(17) * 1.18 +
                                    SoneSpace.xs +
                                    textScaler.scale(12) * 1.18 +
                                    8.0,
                              );
                              final coverHeight = shortWindow
                                  ? compactCoverHeight
                                  : coverMaxEdge + labelsReserve;
                              final lyricsHeight = math.max(
                                120.0,
                                constraints.maxHeight -
                                    (shortWindow ? 120.0 : 160.0),
                              );
                              final stageHeight =
                                  coverHeight +
                                  (lyricsHeight - coverHeight) * lyricsBlend;
                              final cardsVisible = cardsFactor > 0.001;
                              final contentHeight =
                                  stageHeight +
                                  fixedControlsHeight +
                                  (cardsVisible
                                      ? cardsHeight * cardsFactor
                                      : 0.0);
                              final frameHeight = math.max(
                                constraints.maxHeight,
                                contentHeight,
                              );
                              final bodyChildren = <Widget>[
                                SizedBox(
                                  height: stageHeight,
                                  child: GestureDetector(
                                    key: const ValueKey('phone-cube-stage'),
                                    behavior: HitTestBehavior.opaque,
                                    onHorizontalDragStart:
                                        _onHorizontalDragStart,
                                    onHorizontalDragUpdate: (details) =>
                                        _onHorizontalDragUpdate(
                                          details,
                                          stageWidth,
                                        ),
                                    onHorizontalDragEnd: _onHorizontalDragEnd,
                                    onHorizontalDragCancel:
                                        _onHorizontalDragCancel,
                                    child: _CubeTransitionStage(
                                      phase: phase,
                                      width: stageWidth,
                                      cover: _buildCoverFace(
                                        context,
                                        track,
                                        compact: shortWindow,
                                      ),
                                      lyrics: _buildLyricsFace(context, track),
                                    ),
                                  ),
                                ),
                                SizedBox(
                                  height: shortWindow
                                      ? SoneSpace.xs
                                      : SoneSpace.sm,
                                ),
                                _SeekBar(model: model, compact: shortWindow),
                                SizedBox(
                                  height: shortWindow
                                      ? SoneSpace.xs
                                      : SoneSpace.md,
                                ),
                                _Transport(model: model, compact: shortWindow),
                                if (cardsVisible) ...[
                                  const Spacer(),
                                  ClipRect(
                                    child: Align(
                                      alignment: Alignment.topCenter,
                                      heightFactor: cardsFactor,
                                      child: ExcludeSemantics(
                                        excluding: showLyrics,
                                        child: IgnorePointer(
                                          ignoring: lyricsBlend > 0.1,
                                          child: Opacity(
                                            opacity: cardsOpacity,
                                            child: _buildBottomCards(
                                              context,
                                              upcoming,
                                              compact: shortWindow,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ];
                              return SingleChildScrollView(
                                physics: const ClampingScrollPhysics(),
                                child: SizedBox(
                                  height: frameHeight,
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: bodyChildren,
                                  ),
                                ),
                              );
                            },
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

final class _CubeTransitionStage extends StatelessWidget {
  const _CubeTransitionStage({
    required this.phase,
    required this.width,
    required this.cover,
    required this.lyrics,
  });

  final double phase;
  final double width;
  final Widget cover;
  final Widget lyrics;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final base = phase.floor();
    final frac = phase - base;
    final leftWidget = base.isEven ? cover : lyrics;
    final rightWidget = base.isEven ? lyrics : cover;

    if (frac <= 0.001) return leftWidget;
    if (frac >= 0.999) return rightWidget;
    if (reduceMotion) {
      return frac < 0.5 ? leftWidget : rightWidget;
    }

    final leftFace = _buildFace(
      child: leftWidget,
      translateX: -frac * width,
      angle: -frac * (math.pi / 2),
      alignment: Alignment.centerRight,
      shadeAlpha: (frac * 0.42).clamp(0.0, 0.42),
    );
    final rightFace = _buildFace(
      child: rightWidget,
      translateX: (1 - frac) * width,
      angle: (1 - frac) * (math.pi / 2),
      alignment: Alignment.centerLeft,
      shadeAlpha: ((1 - frac) * 0.42).clamp(0.0, 0.42),
    );

    return Stack(
      clipBehavior: Clip.none,
      fit: StackFit.expand,
      children: frac < 0.5 ? [rightFace, leftFace] : [leftFace, rightFace],
    );
  }

  Widget _buildFace({
    required Widget child,
    required double translateX,
    required double angle,
    required Alignment alignment,
    required double shadeAlpha,
  }) {
    final matrix = Matrix4.identity()
      ..setEntry(3, 2, -0.0011)
      ..rotateY(angle);
    return Transform.translate(
      offset: Offset(translateX, 0),
      child: Transform(
        alignment: alignment,
        transform: matrix,
        child: Stack(
          fit: StackFit.expand,
          children: [
            child,
            if (shadeAlpha > 0.005)
              IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: shadeAlpha),
                    borderRadius: BorderRadius.circular(SoneRadius.panel),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

final class _PanelHeading extends StatelessWidget {
  const _PanelHeading({required this.title, this.onClose});

  final String title;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        SoneSpace.lg,
        SoneSpace.sm,
        SoneSpace.sm,
        SoneSpace.sm,
      ),
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              header: true,
              child: Text(title, style: SoneType.sectionTitle),
            ),
          ),
          if (onClose case final close?)
            SoneIconButton(
              icon: Icons.close_rounded,
              tooltip: AppLocalizations.of(context).close,
              onPressed: close,
            )
          else
            const SizedBox(height: 36),
        ],
      ),
    );
  }
}

final class _TrackLabels extends StatelessWidget {
  const _TrackLabels({
    required this.track,
    this.playback,
    this.titleSize = 14,
    this.subtitleSize = 12,
    this.marquee = false,
    this.fadeColor = SonePalette.surface,
  });

  final ShellTrack? track;
  final ShellController? playback;
  final double titleSize;
  final double subtitleSize;
  final bool marquee;
  final Color fadeColor;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final track = this.track;
    final failed = playback?.hasPlaybackError == true;
    final title = track == null
        ? failed
              ? l10n.audioFailed
              : l10n.nothingPlaying
        : _displayTitle(l10n, track);
    final artist = track == null
        ? l10n.pickTrack
        : track.artist.isEmpty
        ? l10n.unknownArtist
        : track.artist;
    final titleStyle = SoneType.title.copyWith(
      fontSize: titleSize,
      color: track == null && failed
          ? Theme.of(context).colorScheme.error
          : null,
      height: 1.15,
    );
    final subtitleStyle = SoneType.metadata.copyWith(
      fontSize: subtitleSize,
      height: 1.15,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      spacing: SoneSpace.xs,
      children: [
        Semantics(
          container: track == null && failed,
          liveRegion: track == null && failed,
          child: marquee && (track != null || !failed)
              ? _MarqueeText(
                  text: title,
                  style: titleStyle,
                  fadeColor: fadeColor,
                )
              : Text(
                  title,
                  maxLines: track == null && failed ? 2 : 1,
                  overflow: TextOverflow.ellipsis,
                  style: titleStyle,
                ),
        ),
        if (failed && track != null)
          Semantics(
            container: true,
            liveRegion: true,
            child: Text(
              l10n.audioFailed,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: subtitleStyle.copyWith(
                color: Theme.of(context).colorScheme.error,
              ),
            ),
          )
        else if (!failed)
          if (marquee)
            _MarqueeText(
              text: artist,
              style: subtitleStyle,
              fadeColor: fadeColor,
            )
          else
            Text(
              artist,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: subtitleStyle,
            ),
      ],
    );
  }
}

/// Scrolls overflowing labels, then fades out before returning to the start.
final class _MarqueeText extends StatefulWidget {
  const _MarqueeText({
    required this.text,
    required this.style,
    required this.fadeColor,
  });

  final String text;
  final TextStyle style;
  final Color fadeColor;

  @override
  State<_MarqueeText> createState() => _MarqueeTextState();
}

class _MarqueeTextState extends State<_MarqueeText> {
  static const _startPause = Duration(milliseconds: 2200);
  static const _endPause = Duration(milliseconds: 1200);
  static const _fadeDuration = Duration(milliseconds: 260);
  static const _pixelsPerSecond = 26.0;
  static const _edgeFadeWidth = 18.0;

  final _scrollController = ScrollController(keepScrollOffset: false);
  Timer? _timer;
  double? _textWidth;
  double _overflow = 0;
  bool _visible = true;
  bool _scheduled = false;
  int _cycleId = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _textWidth = null;
  }

  @override
  void didUpdateWidget(covariant _MarqueeText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text || oldWidget.style != widget.style) {
      _textWidth = null;
      _resetCycle();
    }
  }

  @override
  void dispose() {
    _cycleId++;
    _timer?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  void _resetCycle() {
    _cycleId++;
    _timer?.cancel();
    _scheduled = false;
    _visible = true;
  }

  void _schedule() {
    if (_scheduled) return;
    _scheduled = true;
    final cycle = _cycleId;
    _timer?.cancel();
    _timer = Timer(_startPause, () async {
      if (!mounted || cycle != _cycleId || !_scrollController.hasClients) {
        return;
      }
      final maxScroll = _scrollController.position.maxScrollExtent;
      if (maxScroll <= 1) return;
      final ms = ((maxScroll / _pixelsPerSecond) * 1000).round().clamp(
        1200,
        16000,
      );
      await _scrollController.animateTo(
        maxScroll,
        duration: Duration(milliseconds: ms),
        curve: Curves.linear,
      );
      if (!mounted || cycle != _cycleId) return;
      _timer = Timer(_endPause, () {
        if (!mounted || cycle != _cycleId) return;
        setState(() => _visible = false);
      });
    });
  }

  void _restartAfterFade() {
    if (_visible || !_scrollController.hasClients) return;
    _scrollController.jumpTo(0);
    setState(() {
      _visible = true;
      _scheduled = false;
    });
  }

  double _measure(BuildContext context) {
    var style = DefaultTextStyle.of(context).style.merge(widget.style);
    if (MediaQuery.boldTextOf(context)) {
      style = style.merge(const TextStyle(fontWeight: FontWeight.bold));
    }
    final painter = TextPainter(
      text: TextSpan(text: widget.text, style: style),
      maxLines: 1,
      locale: Localizations.maybeLocaleOf(context),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }

  @override
  Widget build(BuildContext context) {
    final disableAnimations = MediaQuery.disableAnimationsOf(context);

    return LayoutBuilder(
      builder: (context, constraints) {
        final overflow = disableAnimations
            ? 0.0
            : math.max(
                0.0,
                (_textWidth ??= _measure(context)) - constraints.maxWidth,
              );
        if ((_overflow - overflow).abs() > 1 ||
            (_overflow > 1) != (overflow > 1)) {
          _overflow = overflow;
          _resetCycle();
        }
        if (overflow <= 1) {
          return Text(
            widget.text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: widget.style,
          );
        }

        _schedule();
        final textDirection = Directionality.of(context);
        return Semantics(
          label: widget.text,
          child: ExcludeSemantics(
            child: AnimatedOpacity(
              key: ValueKey(_cycleId),
              opacity: _visible ? 1 : 0,
              duration: _fadeDuration,
              onEnd: _restartAfterFade,
              child: ShaderMask(
                blendMode: BlendMode.dstIn,
                shaderCallback: (bounds) {
                  final fadeStop = bounds.width > 0
                      ? (1 - _edgeFadeWidth / bounds.width).clamp(0.0, 1.0)
                      : 1.0;
                  return LinearGradient(
                    begin: AlignmentDirectional.centerStart,
                    end: AlignmentDirectional.centerEnd,
                    colors: const [
                      Color(0xFFFFFFFF),
                      Color(0xFFFFFFFF),
                      Color(0x00FFFFFF),
                    ],
                    stops: [0.0, fadeStop, 1.0],
                  ).createShader(bounds, textDirection: textDirection);
                },
                child: SingleChildScrollView(
                  controller: _scrollController,
                  scrollDirection: Axis.horizontal,
                  physics: const NeverScrollableScrollPhysics(),
                  padding: const EdgeInsetsDirectional.only(
                    end: _edgeFadeWidth,
                  ),
                  child: Text(
                    widget.text,
                    maxLines: 1,
                    softWrap: false,
                    style: widget.style,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

enum _QueueAction { up, down, remove }

final class _QueueSliver extends StatelessWidget {
  const _QueueSliver({required this.model, this.touch = false});

  final ShellController model;
  final bool touch;

  int _resolveTrack(List<ShellTrack> snapshot, int index) {
    final current = model.upcoming;
    if (identical(current, snapshot)) return index;
    final track = snapshot[index];
    return current.indexWhere((item) => item.id == track.id);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final tracks = model.upcoming;
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(
        SoneSpace.sm,
        0,
        SoneSpace.sm,
        SoneSpace.lg,
      ),
      sliver: tracks.isEmpty
          ? SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.all(SoneSpace.sm),
                child: Text(l10n.queueEmpty, style: SoneType.metadata),
              ),
            )
          : SliverReorderableList(
              itemCount: tracks.length,
              onReorder: (oldIndex, newIndex) {
                final to = newIndex > oldIndex ? newIndex - 1 : newIndex;
                if (oldIndex != to && identical(model.upcoming, tracks)) {
                  model.moveUpcoming(oldIndex, to);
                }
              },
              proxyDecorator: (child, index, animation) => Material(
                color: SonePalette.elevated,
                elevation: 6,
                borderRadius: BorderRadius.circular(SoneRadius.control),
                child: child,
              ),
              itemBuilder: (context, index) {
                final track = tracks[index];
                final title = _displayTitle(l10n, track);
                return Row(
                  key: ValueKey(track.id),
                  children: [
                    Expanded(
                      child: Tooltip(
                        message: l10n.playNamed(title),
                        child: SoneTapCard(
                          color: Colors.transparent,
                          radius: SoneRadius.control,
                          pressedScale: 0.985,
                          onTap: () {
                            final currentIndex = _resolveTrack(tracks, index);
                            if (currentIndex >= 0) {
                              model.playUpcoming(currentIndex);
                            }
                          },
                          child: Padding(
                            padding: const EdgeInsets.all(SoneSpace.sm),
                            child: Row(
                              spacing: SoneSpace.sm,
                              children: [
                                TrackArtwork(
                                  artwork: track.artwork,
                                  localPath: track.localPath,
                                  title: track.title,
                                  artist: track.artist,
                                  album: track.album,
                                  size: 36,
                                  priority: true,
                                ),
                                Expanded(child: _TrackLabels(track: track)),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    PopupMenuButton<_QueueAction>(
                      tooltip: l10n.actionsNamed(title),
                      icon: const Icon(
                        Icons.more_horiz_rounded,
                        color: SonePalette.muted,
                      ),
                      padding: EdgeInsets.zero,
                      iconSize: touch ? 24 : 20,
                      onSelected: (action) {
                        final currentIndex = _resolveTrack(tracks, index);
                        if (currentIndex < 0) return;
                        switch (action) {
                          case _QueueAction.up:
                            model.moveUpcoming(currentIndex, currentIndex - 1);
                          case _QueueAction.down:
                            model.moveUpcoming(currentIndex, currentIndex + 1);
                          case _QueueAction.remove:
                            model.removeUpcoming(currentIndex);
                        }
                      },
                      itemBuilder: (context) => [
                        PopupMenuItem(
                          value: _QueueAction.up,
                          enabled: index > 0,
                          child: Text(l10n.moveUp),
                        ),
                        PopupMenuItem(
                          value: _QueueAction.down,
                          enabled: index < tracks.length - 1,
                          child: Text(l10n.moveDown),
                        ),
                        PopupMenuItem(
                          value: _QueueAction.remove,
                          child: Text(l10n.removeFromQueue),
                        ),
                      ],
                    ),
                    if (tracks.length > 1)
                      ReorderableDragStartListener(
                        index: index,
                        child: MouseRegion(
                          cursor: SystemMouseCursors.grab,
                          child: Tooltip(
                            message: l10n.reorderQueue,
                            excludeFromSemantics: true,
                            child: SizedBox(
                              width: touch ? 48 : 30,
                              height: touch ? 48 : 44,
                              child: const Icon(
                                Icons.drag_handle_rounded,
                                size: 19,
                                color: SonePalette.muted,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
    );
  }
}

final class _SeekBar extends StatefulWidget {
  const _SeekBar({
    required this.model,
    this.desktop = false,
    this.compact = false,
  });

  final ShellController model;
  final bool desktop;
  final bool compact;

  @override
  State<_SeekBar> createState() => _SeekBarState();
}

final class _SeekBarState extends State<_SeekBar>
    with SingleTickerProviderStateMixin {
  double? _preview;
  double? _pendingSeek;
  double? _preSeekPositionMs;
  Timer? _pendingTimer;
  ValueListenable<Duration>? _listenedPosition;
  Object? _lastTrackId;
  double _lastNormalizedProgress = 0;
  double _animFromNormalized = 0;
  late final AnimationController _switchController;

  @override
  void initState() {
    super.initState();
    _switchController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    );
    _lastTrackId = widget.model.current?.id;
    _attachPositionListener();
  }

  void _attachPositionListener() {
    final target = widget.model.position;
    if (identical(_listenedPosition, target)) return;
    _listenedPosition?.removeListener(_onPositionChanged);
    _listenedPosition = target..addListener(_onPositionChanged);
  }

  void _clearPendingSeek() {
    _pendingTimer?.cancel();
    _pendingTimer = null;
    _pendingSeek = null;
    _preSeekPositionMs = null;
  }

  void _onPositionChanged() {
    final pending = _pendingSeek;
    if (pending == null) return;
    final currentMs = widget.model.position.value.inMilliseconds.toDouble();
    final preSeek = _preSeekPositionMs;
    final moved =
        preSeek == null ||
        (currentMs - preSeek).abs() > 50 ||
        (currentMs - pending).abs() <= 50;
    if (moved && (currentMs - pending).abs() <= 600) {
      if (mounted) {
        setState(_clearPendingSeek);
      } else {
        _clearPendingSeek();
      }
    }
  }

  @override
  void didUpdateWidget(_SeekBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.model, widget.model)) {
      _attachPositionListener();
    }
    final trackId = widget.model.current?.id;
    if (trackId != _lastTrackId) {
      _preview = null;
      _clearPendingSeek();
      if (_lastTrackId != null &&
          trackId != null &&
          _lastNormalizedProgress > 0) {
        _animFromNormalized = _currentVisualNormalized();
        _switchController.forward(from: 0);
      } else {
        _switchController.stop();
      }
      _lastTrackId = trackId;
    } else if (!widget.model.canSeek) {
      _preview = null;
      _clearPendingSeek();
    }
  }

  @override
  void dispose() {
    _pendingTimer?.cancel();
    _listenedPosition?.removeListener(_onPositionChanged);
    _switchController.dispose();
    super.dispose();
  }

  double _currentVisualNormalized() {
    if (_switchController.isAnimating) {
      final t = Curves.easeOutCubic.transform(_switchController.value);
      return _animFromNormalized +
          (_lastNormalizedProgress - _animFromNormalized) * t;
    }
    return _lastNormalizedProgress;
  }

  Duration _asDuration(double value) => Duration(milliseconds: value.round());

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final model = widget.model;
    final trackId = model.current?.id;
    final duration = model.playbackDuration > Duration.zero
        ? model.playbackDuration
        : (model.current?.duration ?? Duration.zero);
    final end = duration.inMilliseconds.toDouble();
    final hasDuration = end > 0;
    final enabled = model.canSeek && hasDuration;
    final desktop = widget.desktop;
    final compact = widget.compact;
    final sliderHeight = compact ? 18.0 : (desktop ? 24.0 : 36.0);
    final totalText = hasDuration ? formatDuration(duration) : '—';
    final total = AnimatedSwitcher(
      duration: const Duration(milliseconds: 220),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      layoutBuilder: (currentChild, previousChildren) => Stack(
        alignment: Alignment.centerRight,
        children: [...previousChildren, ?currentChild],
      ),
      transitionBuilder: (child, animation) =>
          FadeTransition(opacity: animation, child: child),
      child: _TimeLabel(totalText, key: ValueKey<String>(totalText)),
    );
    final seek = ValueListenableBuilder<Duration>(
      valueListenable: model.position,
      builder: (context, position, _) {
        final activeTarget = enabled ? (_preview ?? _pendingSeek) : null;
        final rawValue = (activeTarget ?? position.inMilliseconds.toDouble())
            .clamp(0.0, hasDuration ? end : 0.0)
            .toDouble();
        final targetNormalized = hasDuration
            ? (rawValue / end).clamp(0.0, 1.0)
            : 0.0;
        if (activeTarget == null) {
          _lastNormalizedProgress = targetNormalized;
        }
        final time = hasDuration
            ? formatDuration(_asDuration(rawValue))
            : position > Duration.zero
            ? formatDuration(position)
            : '—';
        final elapsed = _TimeLabel(time, active: _preview != null);
        Widget buildSliderForValue(double sliderValue) {
          Widget slider = SizedBox(
            height: sliderHeight,
            child: Semantics(
              label: l10n.playbackPosition,
              child: Slider(
                value: sliderValue,
                max: hasDuration ? end : 1,
                label: time,
                onChangeStart: enabled
                    ? (value) {
                        _switchController.stop();
                        _clearPendingSeek();
                        setState(() => _preview = value);
                      }
                    : null,
                onChanged: enabled
                    ? (value) => setState(() => _preview = value)
                    : null,
                onChangeEnd: enabled
                    ? (value) {
                        if (model.canSeek && model.current?.id == trackId) {
                          _preSeekPositionMs = model
                              .position
                              .value
                              .inMilliseconds
                              .toDouble();
                          _pendingSeek = value;
                          _pendingTimer?.cancel();
                          _pendingTimer = Timer(
                            const Duration(milliseconds: 750),
                            () {
                              _pendingTimer = null;
                              if (!mounted || _pendingSeek == null) return;
                              setState(_clearPendingSeek);
                            },
                          );
                          _preview = null;
                          model.seek(_asDuration(value));
                          if (mounted) setState(() {});
                        } else {
                          setState(() {
                            _preview = null;
                            _clearPendingSeek();
                          });
                        }
                      }
                    : null,
                semanticFormatterCallback: (value) =>
                    formatDuration(_asDuration(value)),
              ),
            ),
          );
          if (!enabled && model.isLoading && hasDuration) {
            final baseTheme = SliderTheme.of(context);
            final accent = SonePalette.of(context).accent;
            slider = SliderTheme(
              data: baseTheme.copyWith(
                disabledActiveTrackColor: baseTheme.activeTrackColor ?? accent,
                disabledInactiveTrackColor:
                    baseTheme.inactiveTrackColor ?? SonePalette.border,
                disabledThumbColor: baseTheme.thumbColor ?? accent,
              ),
              child: slider,
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            spacing: SoneSpace.sm,
            children: [
              elapsed,
              Expanded(child: slider),
              total,
            ],
          );
        }

        if (_switchController.isAnimating &&
            activeTarget == null &&
            hasDuration) {
          return AnimatedBuilder(
            animation: _switchController,
            builder: (context, _) {
              final t = Curves.easeOutCubic.transform(_switchController.value);
              final ratio =
                  (_animFromNormalized +
                          (targetNormalized - _animFromNormalized) * t)
                      .clamp(0.0, 1.0);
              return buildSliderForValue(ratio * end);
            },
          );
        }
        return buildSliderForValue(rawValue);
      },
    );
    return SoneScaledSliderHost(
      child: SliderTheme(
        data: desktop
            ? _desktopSliderTheme(context)
            : _playerSliderTheme(context),
        child: seek,
      ),
    );
  }
}

final class _TimeLabel extends StatelessWidget {
  const _TimeLabel(this.text, {super.key, this.active = false});

  final String text;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: active
          ? SoneType.time.copyWith(color: SonePalette.of(context).accent)
          : SoneType.time,
    );
  }
}

SliderThemeData _desktopSliderTheme(BuildContext context) {
  return SliderTheme.of(context).copyWith(
    trackHeight: 3,
    thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 4),
    overlayShape: const RoundSliderOverlayShape(overlayRadius: 11),
    padding: const EdgeInsets.symmetric(horizontal: 5),
  );
}

SliderThemeData _playerSliderTheme(BuildContext context) {
  return SliderTheme.of(context).copyWith(
    trackHeight: 4,
    thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
    overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
    padding: const EdgeInsets.symmetric(horizontal: 6),
  );
}

final class _Volume extends StatelessWidget {
  const _Volume({required this.model});

  final ShellController model;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final volume = model.volume;
    String percent(double value) => l10n.percent((value * 100).round());
    return SoneScaledSliderHost(
      child: Row(
        children: [
          Icon(
            volume == 0
                ? Icons.volume_off_rounded
                : volume < 0.5
                ? Icons.volume_down_rounded
                : Icons.volume_up_rounded,
            size: 18,
            color: model.current == null ? SonePalette.dim : SonePalette.muted,
          ),
          Expanded(
            child: SliderTheme(
              data: _desktopSliderTheme(context),
              child: Semantics(
                label: l10n.volume,
                child: Slider(
                  value: volume,
                  label: percent(volume),
                  onChanged: model.current == null ? null : model.setVolume,
                  semanticFormatterCallback: percent,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Collapses the desktop volume slider into an icon + popover on narrow widths
/// so the slider never gets squished to a few pixels.
final class _CompactVolumeButton extends StatelessWidget {
  const _CompactVolumeButton({required this.model});

  final ShellController model;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final volume = model.volume;
    return SoneIconButton(
      key: const ValueKey('desktop-compact-volume-button'),
      icon: volume == 0
          ? Icons.volume_off_rounded
          : volume < 0.5
          ? Icons.volume_down_rounded
          : Icons.volume_up_rounded,
      tooltip: l10n.volume,
      size: 36,
      onPressed: model.current == null
          ? null
          : () async {
              final box = context.findRenderObject() as RenderBox?;
              final overlay =
                  Overlay.of(context).context.findRenderObject() as RenderBox?;
              if (box == null || overlay == null) return;
              final pos = box.localToGlobal(Offset.zero, ancestor: overlay);
              final rect = RelativeRect.fromRect(
                Rect.fromLTWH(pos.dx - 130, pos.dy - 54, 166, 44),
                Offset.zero & overlay.size,
              );
              await showMenu<void>(
                context: context,
                position: rect,
                color: SonePalette.elevated,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(SoneRadius.panel),
                  side: BorderSide(color: SonePalette.cardBorder),
                ),
                items: [
                  PopupMenuItem<void>(
                    enabled: false,
                    padding: const EdgeInsets.symmetric(
                      horizontal: SoneSpace.md,
                    ),
                    child: SizedBox(
                      width: 140,
                      child: ListenableBuilder(
                        listenable: model,
                        builder: (context, _) => _Volume(model: model),
                      ),
                    ),
                  ),
                ],
              );
            },
    );
  }
}

final class _Transport extends StatelessWidget {
  const _Transport({
    required this.model,
    this.desktop = false,
    this.compact = false,
  });

  final ShellController model;
  final bool desktop;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final enabled = model.current != null;
    final repeat = model.repeat;
    final size = desktop
        ? 36.0
        : compact
        ? 38.0
        : 48.0;
    final iconSize = desktop
        ? 20.0
        : compact
        ? 20.0
        : 24.0;
    final shuffle = SoneIconButton(
      icon: Icons.shuffle_rounded,
      tooltip: model.shuffle ? l10n.disableShuffle : l10n.shuffle,
      onPressed: enabled ? model.toggleShuffle : null,
      selected: model.shuffle,
      size: size,
      iconSize: iconSize,
    );
    final previous = SoneIconButton(
      icon: Icons.skip_previous_rounded,
      tooltip: l10n.previousTrack,
      onPressed: model.canPrevious || model.isPlaying ? model.previous : null,
      size: size,
      iconSize: iconSize + 4,
    );
    final next = SoneIconButton(
      icon: Icons.skip_next_rounded,
      tooltip: l10n.nextTrack,
      onPressed: model.canNext ? model.next : null,
      size: size,
      iconSize: iconSize + 4,
    );
    final repeatButton = SoneIconButton(
      icon: repeat == playback.RepeatMode.one
          ? Icons.repeat_one_rounded
          : Icons.repeat_rounded,
      tooltip: switch (repeat) {
        playback.RepeatMode.off => l10n.repeatOff,
        playback.RepeatMode.all => l10n.repeatAll,
        playback.RepeatMode.one => l10n.repeatOne,
      },
      onPressed: enabled ? model.cycleRepeat : null,
      selected: repeat != playback.RepeatMode.off,
      size: size,
      iconSize: iconSize,
    );
    final play = _PlayPauseButton(
      model: model,
      filled: true,
      size: desktop
          ? 38
          : compact
          ? 46
          : 64,
    );
    if (desktop) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        spacing: SoneSpace.xs,
        children: [shuffle, previous, play, next, repeatButton],
      );
    }
    return Row(
      children: [
        Expanded(child: Center(child: shuffle)),
        Expanded(child: Center(child: previous)),
        play,
        Expanded(child: Center(child: next)),
        Expanded(child: Center(child: repeatButton)),
      ],
    );
  }
}

final class _FavoriteButton extends StatelessWidget {
  const _FavoriteButton({required this.model, this.size = 36});

  final ShellController model;
  final double size;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final track = model.current;
    final favorite = track != null && model.isFavorite(track);
    return SoneIconButton(
      icon: favorite ? Icons.favorite_rounded : Icons.favorite_border_rounded,
      tooltip: favorite ? l10n.removeFavorite : l10n.addFavorite,
      onPressed: track == null ? null : () => model.toggleFavorite(track),
      selected: favorite,
      size: size,
    );
  }
}

final class _PlayPauseButton extends StatefulWidget {
  const _PlayPauseButton({
    required this.model,
    this.filled = false,
    this.size = 48,
  });

  final ShellController model;
  final bool filled;
  final double size;

  @override
  State<_PlayPauseButton> createState() => _PlayPauseButtonState();
}

final class _PlayPauseButtonState extends State<_PlayPauseButton> {
  static const _spinnerDelay = Duration(milliseconds: 380);

  Timer? _loadingTimer;
  bool _showLoadingSpinner = false;

  @override
  void initState() {
    super.initState();
    _syncLoadingState();
  }

  @override
  void didUpdateWidget(_PlayPauseButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncLoadingState();
  }

  void _syncLoadingState() {
    final loading = widget.model.isLoading && !widget.model.hasPlaybackError;
    if (loading) {
      if (_loadingTimer == null && !_showLoadingSpinner) {
        _loadingTimer = Timer(_spinnerDelay, () {
          _loadingTimer = null;
          if (!mounted) return;
          if (widget.model.isLoading && !widget.model.hasPlaybackError) {
            setState(() => _showLoadingSpinner = true);
          }
        });
      }
    } else {
      _loadingTimer?.cancel();
      _loadingTimer = null;
      _showLoadingSpinner = false;
    }
  }

  @override
  void dispose() {
    _loadingTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final model = widget.model;
    final filled = widget.filled;
    final size = widget.size;
    final loading = model.isLoading && !model.hasPlaybackError;
    final Widget control;
    if (_showLoadingSpinner && loading) {
      final accent = SonePalette.of(context).accent;
      control = SizedBox.square(
        dimension: size,
        child: DecoratedBox(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: filled ? accent : Colors.transparent,
          ),
          child: Center(
            child: ExcludeSemantics(
              child: SizedBox.square(
                dimension: 18,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: filled ? SonePalette.background : accent,
                ),
              ),
            ),
          ),
        ),
      );
    } else {
      final showPause = model.isPlaying || loading;
      control = SoneIconButton(
        icon: model.hasPlaybackError
            ? Icons.refresh_rounded
            : showPause
            ? Icons.pause_rounded
            : Icons.play_arrow_rounded,
        tooltip: model.hasPlaybackError
            ? l10n.tryAgain
            : showPause
            ? l10n.pause
            : l10n.play,
        onPressed: model.current == null ? null : model.togglePlayback,
        size: size,
        filled: filled,
        iconSize: filled ? (size >= 60 ? 34 : 24) : 28,
      );
    }
    return Semantics(
      container: loading,
      liveRegion: loading,
      label: loading ? l10n.loadingAudio : null,
      child: control,
    );
  }
}
