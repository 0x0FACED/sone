import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/gestures.dart'
    show PointerScrollEvent, PointerSignalEvent;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/generated/app_localizations.dart';
import '../discovery/external_search_controller.dart';
import '../discovery/yt_dlp_discovery.dart';
import '../local/local_library.dart';
import '../network_proxy.dart';
import '../platform/android_sleep_timer.dart';
import '../platform/linux_window.dart';
import '../playback.dart';
import '../session/session.dart';
import '../transfer/lan_sync_controller.dart';
import '../update/update_controller.dart';
import 'artwork.dart';
import 'components.dart';
import 'connection_view.dart';
import 'design.dart';
import 'lan_sync_drop_ui.dart';
import 'library_view.dart';
import 'local_sources_view.dart';
import 'model.dart';
import 'player_view.dart';
import 'playlist_view.dart';
import 'proxy_dialog.dart';
import 'search_view.dart';
import 'settings_view.dart';
import 'shell_labels.dart';

const _ambientModeEnv = String.fromEnvironment('SONE_AMBIENT_MODE');

final class SoneApp extends StatefulWidget {
  const SoneApp({
    this.playback,
    this.localLibrary,
    this.linuxWindow,
    this.session,
    this.autoStartSession = false,
    this.lanSync,
    this.updates,
    this.discoveryClient,
    this.proxyChecker = const SocketNetworkProxyChecker(),
    this.onNetworkProxyChanged,
    this.onShareFile,
    this.publishMediaControls,
    this.closeAudioRouteMonitor,
    this.sleepTimerNotifier,
    this.demo = false,
    this.ambientMode,
    super.key,
  }) : assert(
         (session == null && localLibrary == null && !demo) || playback != null,
       );

  final PlaybackController? playback;
  final LocalLibraryController? localLibrary;
  final LinuxWindowController? linuxWindow;
  final MusicSession? session;
  final bool autoStartSession;
  final LanSyncController? lanSync;
  final UpdateController? updates;
  final ExternalDiscoveryClient? discoveryClient;
  final NetworkProxyChecker proxyChecker;
  final ValueChanged<NetworkProxyPrefs>? onNetworkProxyChanged;
  final Future<bool> Function(
    String path, {
    String? title,
    String? artist,
    bool forceCleanCopy,
  })?
  onShareFile;
  final Future<Future<void> Function()> Function()? publishMediaControls;
  final Future<void> Function()? closeAudioRouteMonitor;
  final SleepTimerNotifier? sleepTimerNotifier;
  final bool demo;
  final AmbientBackdropMode? ambientMode;

  @override
  State<SoneApp> createState() => _SoneAppState();
}

final class _SoneAppState extends State<SoneApp> {
  late final ShellController? _model;
  late final ExternalSearchController? _externalSearch;
  late final LanSyncController? _lanSync;
  late final bool _ownsLanSync;
  late final AppLifecycleListener _lifecycle;
  Future<Future<void> Function()?>? _mediaControls;
  Future<void>? _closing;
  bool _mediaControlsFailed = false;

  @override
  void initState() {
    super.initState();
    final playback = widget.playback;
    final overrideMode =
        widget.ambientMode ??
        (_ambientModeEnv.isEmpty
            ? null
            : AmbientBackdropMode.parse(_ambientModeEnv));
    final localLib = widget.localLibrary;
    _ownsLanSync = widget.lanSync == null && localLib != null && !widget.demo;
    _lanSync =
        widget.lanSync ??
        (localLib != null && !widget.demo
            ? LanSyncController(localLibrary: localLib)
            : null);
    _model = playback == null
        ? null
        : ShellController(
            playback: playback,
            localLibrary: widget.localLibrary,
            linuxWindow: widget.linuxWindow,
            lanSync: _lanSync,
            session: widget.session,
            demo: widget.demo,
            ambientArtworkOverride: overrideMode?.toPrefs(),
            onNetworkProxyChanged: widget.onNetworkProxyChanged,
            onShareFile: widget.onShareFile,
            sleepTimerNotifier: widget.sleepTimerNotifier,
          );
    final discovery = widget.discoveryClient;
    final model = _model;
    _externalSearch = discovery != null && model != null
        ? ExternalSearchController(
            client: discovery,
            localLibrary: widget.localLibrary,
            onPlayTrack: model.playExternalTrack,
            currentPlayingPath: () => model.currentLocalPath,
            proxyPrefs: model.networkProxy,
          )
        : null;
    _lifecycle = AppLifecycleListener(
      onExitRequested: () async {
        await _close();
        return AppExitResponse.exit;
      },
    );
    final session = widget.session;
    if (session != null && widget.autoStartSession) {
      unawaited(session.start());
    }
    final lanSync = _lanSync;
    if (lanSync != null && lanSync.enabled) {
      unawaited(lanSync.start());
    }
    final publish = widget.publishMediaControls;
    if (publish != null) _mediaControls = _publishControls(publish);
  }

  Future<Future<void> Function()?> _publishControls(
    Future<Future<void> Function()> Function() publish,
  ) async {
    try {
      return await publish();
    } catch (_) {
      if (mounted && _closing == null) {
        setState(() => _mediaControlsFailed = true);
      }
      return null;
    }
  }

  Future<void> _close() => _closing ??= Future.wait<void>([
    _release(() async {
      final stopAdvertising = await _mediaControls;
      await stopAdvertising?.call();
    }),
    _release(() async {
      if (_ownsLanSync) {
        _lanSync?.dispose();
      } else {
        await _lanSync?.stop();
      }
    }),
    _release(() => widget.localLibrary?.close()),
    _release(() => widget.session?.close()),
    _release(() async => widget.updates?.dispose()),
    _release(() => widget.closeAudioRouteMonitor?.call()),
    _release(() async => widget.sleepTimerNotifier?.dispose()),
    _release(() => widget.playback?.dispose()),
  ]);

  static Future<void> _release(Future<void>? Function() operation) async {
    try {
      await operation();
    } catch (_) {
      debugPrint('Sone: a resource did not close cleanly.');
    }
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _externalSearch?.dispose();
    _model?.dispose();
    widget.linuxWindow?.dispose();
    unawaited(_close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final model = _model;
    final home = _home();
    final explicitMode =
        widget.ambientMode ??
        (_ambientModeEnv.isEmpty
            ? null
            : AmbientBackdropMode.parse(_ambientModeEnv));
    final fullScreenMain = explicitMode == AmbientBackdropMode.fullScreen;

    Widget wrapArtwork(Widget child) => widget.localLibrary == null
        ? child
        : TrackArtworkScope(notifier: widget.localLibrary, child: child);

    if (model == null) {
      return AmbientBackdropScope(
        prefs: explicitMode?.toPrefs() ?? const AmbientArtworkPrefs(),
        fullScreenMain: fullScreenMain,
        child: wrapArtwork(
          MaterialApp(
            title: 'Sone',
            debugShowCheckedModeBanner: false,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            theme: buildSoneTheme(),
            home: home,
          ),
        ),
      );
    }
    return wrapArtwork(
      ValueListenableBuilder<AmbientArtworkPrefs>(
        valueListenable: model.ambientArtwork,
        builder: (context, prefs, child) => AmbientBackdropScope(
          prefs: prefs,
          fullScreenMain: fullScreenMain,
          child: child!,
        ),
        child: ListenableBuilder(
          listenable: Listenable.merge([model, model.accent]),
          builder: (context, child) {
            final track = model.current;
            return ArtworkAccentObserver(
              prefs: model.accent.value,
              demo: model.demo,
              artwork: track?.artwork,
              localPath: track?.localPath,
              title: track?.title ?? '',
              artist: track?.artist ?? '',
              album: track?.album ?? '',
              builder: (context, accentColor) =>
                  ValueListenableBuilder<Locale?>(
                    valueListenable: model.localeOverride,
                    child: child,
                    builder: (context, locale, innerChild) => MaterialApp(
                      title: 'Sone',
                      debugShowCheckedModeBanner: false,
                      locale: locale,
                      localizationsDelegates:
                          AppLocalizations.localizationsDelegates,
                      supportedLocales: AppLocalizations.supportedLocales,
                      theme: buildSoneTheme(accentColor),
                      themeAnimationDuration:
                          MediaQuery.disableAnimationsOf(context)
                          ? Duration.zero
                          : const Duration(milliseconds: 220),
                      builder: (context, appChild) => _DesktopZoomHost(
                        model: model,
                        child: appChild ?? const SizedBox.shrink(),
                      ),
                      home: innerChild!,
                    ),
                  ),
            );
          },
          child: home,
        ),
      ),
    );
  }

  Widget _home() {
    final model = _model;
    if (model == null) {
      return const _UnsupportedPlatform();
    }
    return _Workspace(
      model: model,
      localLibrary: widget.localLibrary,
      session: widget.session,
      updates: widget.updates,
      externalSearch: _externalSearch,
      proxyChecker: widget.proxyChecker,
      mediaControlsFailed: _mediaControlsFailed,
      lanSync: _lanSync,
    );
  }
}

final class _DesktopZoomHost extends StatefulWidget {
  const _DesktopZoomHost({required this.model, required this.child});

  final ShellController model;
  final Widget child;

  @override
  State<_DesktopZoomHost> createState() => _DesktopZoomHostState();
}

final class _DesktopZoomHostState extends State<_DesktopZoomHost> {
  static const _badgeDuration = Duration(milliseconds: 1100);
  Timer? _hideBadgeTimer;
  bool _badgeVisible = false;

  bool get _isDesktop => switch (defaultTargetPlatform) {
    TargetPlatform.linux ||
    TargetPlatform.macOS ||
    TargetPlatform.windows => true,
    _ => false,
  };

  @override
  void dispose() {
    _hideBadgeTimer?.cancel();
    super.dispose();
  }

  void _zoomIn() {
    widget.model.zoomIn();
    _showBadge();
  }

  void _zoomOut() {
    widget.model.zoomOut();
    _showBadge();
  }

  void _resetZoom() {
    widget.model.resetUiScale();
    _showBadge();
  }

  void _showBadge() {
    _hideBadgeTimer?.cancel();
    if (!_badgeVisible) {
      setState(() => _badgeVisible = true);
    }
    _hideBadgeTimer = Timer(_badgeDuration, () {
      if (!mounted) return;
      setState(() => _badgeVisible = false);
    });
  }

  bool _isZoomModifierPressed() {
    final keys = HardwareKeyboard.instance;
    if (defaultTargetPlatform == TargetPlatform.macOS) {
      return keys.isMetaPressed || keys.isControlPressed;
    }
    return keys.isControlPressed;
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (!_isDesktop || event is! PointerScrollEvent) return;
    if (!_isZoomModifierPressed()) return;
    final dy = event.scrollDelta.dy;
    if (dy == 0) return;
    if (dy < 0) {
      _zoomIn();
    } else {
      _zoomOut();
    }
  }

  static EdgeInsets _scaleInsets(EdgeInsets insets, double scale) =>
      EdgeInsets.fromLTRB(
        insets.left / scale,
        insets.top / scale,
        insets.right / scale,
        insets.bottom / scale,
      );

  @override
  Widget build(BuildContext context) {
    if (!_isDesktop) return widget.child;
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    final bindings = <ShortcutActivator, VoidCallback>{
      const SingleActivator(LogicalKeyboardKey.equal, control: true): _zoomIn,
      const SingleActivator(
        LogicalKeyboardKey.equal,
        control: true,
        shift: true,
      ): _zoomIn,
      const SingleActivator(LogicalKeyboardKey.add, control: true): _zoomIn,
      const SingleActivator(LogicalKeyboardKey.add, control: true, shift: true):
          _zoomIn,
      const SingleActivator(LogicalKeyboardKey.numpadAdd, control: true):
          _zoomIn,
      const SingleActivator(LogicalKeyboardKey.minus, control: true): _zoomOut,
      const SingleActivator(LogicalKeyboardKey.numpadSubtract, control: true):
          _zoomOut,
      const SingleActivator(LogicalKeyboardKey.digit0, control: true):
          _resetZoom,
      const SingleActivator(LogicalKeyboardKey.numpad0, control: true):
          _resetZoom,
      if (defaultTargetPlatform == TargetPlatform.macOS) ...{
        const SingleActivator(LogicalKeyboardKey.equal, meta: true): _zoomIn,
        const SingleActivator(
          LogicalKeyboardKey.equal,
          meta: true,
          shift: true,
        ): _zoomIn,
        const SingleActivator(LogicalKeyboardKey.add, meta: true): _zoomIn,
        const SingleActivator(LogicalKeyboardKey.add, meta: true, shift: true):
            _zoomIn,
        const SingleActivator(LogicalKeyboardKey.numpadAdd, meta: true):
            _zoomIn,
        const SingleActivator(LogicalKeyboardKey.minus, meta: true): _zoomOut,
        const SingleActivator(LogicalKeyboardKey.numpadSubtract, meta: true):
            _zoomOut,
        const SingleActivator(LogicalKeyboardKey.digit0, meta: true):
            _resetZoom,
        const SingleActivator(LogicalKeyboardKey.numpad0, meta: true):
            _resetZoom,
      },
    };
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerSignal: _onPointerSignal,
      child: CallbackShortcuts(
        bindings: bindings,
        child: ValueListenableBuilder<double>(
          valueListenable: widget.model.uiScale,
          child: widget.child,
          builder: (context, scale, child) {
            final scaled = scale == 1.0
                ? child!
                : LayoutBuilder(
                    builder: (context, constraints) {
                      if (!constraints.hasBoundedWidth ||
                          !constraints.hasBoundedHeight ||
                          constraints.maxWidth <= 0 ||
                          constraints.maxHeight <= 0) {
                        return child!;
                      }
                      final logicalWidth = constraints.maxWidth / scale;
                      final logicalHeight = constraints.maxHeight / scale;
                      final media = MediaQuery.of(context);
                      return MediaQuery(
                        data: media.copyWith(
                          size: Size(logicalWidth, logicalHeight),
                          devicePixelRatio: media.devicePixelRatio * scale,
                          padding: _scaleInsets(media.padding, scale),
                          viewPadding: _scaleInsets(media.viewPadding, scale),
                          viewInsets: _scaleInsets(media.viewInsets, scale),
                        ),
                        child: FittedBox(
                          fit: BoxFit.fill,
                          child: SizedBox(
                            width: logicalWidth,
                            height: logicalHeight,
                            child: child,
                          ),
                        ),
                      );
                    },
                  );
            final percent = (scale * 100).round();
            return SoneUiScale(
              scale: scale,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  scaled,
                  if (_badgeVisible || !disableAnimations)
                    Positioned(
                      top: SoneSpace.lg,
                      left: 0,
                      right: 0,
                      child: IgnorePointer(
                        child: Center(
                          child: AnimatedOpacity(
                            opacity: _badgeVisible ? 1.0 : 0.0,
                            duration: disableAnimations
                                ? Duration.zero
                                : const Duration(milliseconds: 160),
                            child: Container(
                              key: const ValueKey('desktop_zoom_badge'),
                              padding: const EdgeInsets.symmetric(
                                horizontal: SoneSpace.md,
                                vertical: SoneSpace.sm,
                              ),
                              decoration: BoxDecoration(
                                color: SonePalette.elevated,
                                borderRadius: BorderRadius.circular(
                                  SoneRadius.control,
                                ),
                                border: Border.all(color: SonePalette.border),
                              ),
                              child: Text(
                                '$percent%',
                                style: const TextStyle(
                                  color: SonePalette.foreground,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  decoration: TextDecoration.none,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

final class _Workspace extends StatefulWidget {
  const _Workspace({
    required this.model,
    required this.localLibrary,
    required this.session,
    required this.updates,
    required this.externalSearch,
    required this.proxyChecker,
    required this.mediaControlsFailed,
    this.lanSync,
  });
  final ShellController model;
  final LocalLibraryController? localLibrary;
  final MusicSession? session;
  final UpdateController? updates;
  final ExternalSearchController? externalSearch;
  final NetworkProxyChecker proxyChecker;
  final bool mediaControlsFailed;
  final LanSyncController? lanSync;

  @override
  State<_Workspace> createState() => _WorkspaceState();
}

final class _WorkspaceState extends State<_Workspace> {
  static const _desktopMin = 640.0;
  static const _sidebarMin = 960.0;
  static const _panelMin = 1200.0;

  ShellController get _model => widget.model;
  final _scaffold = GlobalKey<ScaffoldState>();
  final _phoneHeader = GlobalKey();
  final _searchFocus = FocusNode(debugLabel: 'Sone search');
  bool _showPanel = true;
  bool _drawerOpen = false;
  bool _nowPlayingOpen = false;
  NowPlayingPanelTab _panelTab = NowPlayingPanelTab.queue;

  @override
  void initState() {
    super.initState();
    _model.onOpenPlayerRequested = _openNowPlayingFromNotification;
  }

  @override
  void didUpdateWidget(covariant _Workspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.model != widget.model) {
      if (oldWidget.model.onOpenPlayerRequested ==
          _openNowPlayingFromNotification) {
        oldWidget.model.onOpenPlayerRequested = null;
      }
      _model.onOpenPlayerRequested = _openNowPlayingFromNotification;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final l10n = AppLocalizations.of(context);
    _model.setSleepTimerNotificationStrings(
      SleepTimerNotificationStrings(
        title: l10n.sleepTimerTitle,
        countdownBody: l10n.sleepTimerNotificationEndsAt('{time}'),
        endOfTrackBody: l10n.sleepTimerActiveEndOfTrack,
        cancelLabel: l10n.sleepTimerNotificationCancel,
      ),
    );
  }

  void _selectPanelTab(
    NowPlayingPanelTab tab, {
    required bool canPin,
    required bool toggleIfActive,
  }) {
    final visible = canPin ? _showPanel : _drawerOpen;
    if (visible && _panelTab == tab && toggleIfActive) {
      if (canPin) {
        setState(() => _showPanel = false);
      } else {
        _scaffold.currentState?.closeEndDrawer();
      }
      return;
    }
    setState(() {
      _panelTab = tab;
      if (canPin) _showPanel = true;
    });
    if (!canPin && !_drawerOpen) {
      _scaffold.currentState?.openEndDrawer();
    }
  }

  @override
  void dispose() {
    if (_model.onOpenPlayerRequested == _openNowPlayingFromNotification) {
      _model.onOpenPlayerRequested = null;
    }
    _searchFocus.dispose();
    super.dispose();
  }

  double _phoneHeaderHeight() => _phoneHeader.currentContext!.size!.height;

  void _switchTo(LibrarySection section, [String? value]) {
    if (section != LibrarySection.library) _searchFocus.unfocus();
    _model.setScope(section, value);
  }

  void _focusLibrarySearch() {
    _model.setScope(LibrarySection.library);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _model.section != LibrarySection.library) return;
      final input = _searchFocus.context;
      if (input != null) Scrollable.ensureVisible(input);
      _searchFocus.requestFocus();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _openNowPlaying() async {
    if (_nowPlayingOpen) return;
    _nowPlayingOpen = true;
    try {
      await openNowPlayingSheet(context, _model);
    } finally {
      _nowPlayingOpen = false;
    }
  }

  void _openNowPlayingFromNotification() {
    if (!mounted || _model.current == null) return;
    final width = MediaQuery.sizeOf(context).width;
    if (width < _desktopMin) {
      unawaited(_openNowPlaying());
      return;
    }
    if (width >= _panelMin) {
      if (!_showPanel) setState(() => _showPanel = true);
    } else if (!_drawerOpen) {
      _scaffold.currentState?.openEndDrawer();
    }
  }

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true):
            _focusLibrarySearch,
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true):
            _focusLibrarySearch,
        const SingleActivator(LogicalKeyboardKey.mediaPlayPause):
            _model.togglePlayback,
        const SingleActivator(LogicalKeyboardKey.mediaTrackNext): _model.next,
        const SingleActivator(LogicalKeyboardKey.mediaTrackPrevious):
            _model.previous,
      },
      child: Focus(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth;
            final phone = width < _desktopMin;
            final rail = width < _sidebarMin;
            final canPin = width >= _panelMin;
            final pinned = canPin && _showPanel;
            final library = RepaintBoundary(
              child: FocusTraversalGroup(
                child: ListenableBuilder(
                  listenable: _model,
                  builder: (context, _) => Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (widget.mediaControlsFailed)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(
                            SoneSpace.xl,
                            SoneSpace.md,
                            SoneSpace.xl,
                            0,
                          ),
                          child: Text(
                            AppLocalizations.of(
                              context,
                            ).mediaControlsUnavailable,
                            style: SoneType.metadata,
                          ),
                        ),
                      Expanded(
                        child: switch (_model.section) {
                          LibrarySection.settings => SettingsView(
                            model: _model,
                            compact: phone,
                            localLibrary: widget.localLibrary,
                            session: widget.session,
                            updates: widget.updates,
                            proxyChecker: widget.proxyChecker,
                          ),
                          LibrarySection.search => SearchView(
                            compact: phone,
                            controller: widget.externalSearch,
                            currentLocalPath: _model.currentLocalPath,
                            onOpenProxySettings: () => unawaited(
                              showProxySettingsSheet(
                                context,
                                model: _model,
                                checker: widget.proxyChecker,
                              ),
                            ),
                          ),
                          _ => LibraryView(
                            model: _model,
                            compact: phone,
                            searchFocus: _searchFocus,
                            underlayHeaderHeight: phone
                                ? _phoneHeaderHeight
                                : null,
                            titleActions:
                                (_model.section == LibrarySection.library ||
                                        _model.section ==
                                            LibrarySection.source) &&
                                    (widget.localLibrary != null ||
                                        widget.session != null)
                                ? _LibraryRefresh(
                                    localLibrary: widget.localLibrary,
                                    session: widget.session,
                                    compact: phone,
                                    showActions:
                                        _model.section ==
                                        LibrarySection.library,
                                  )
                                : null,
                            sourceControls:
                                (widget.localLibrary != null ||
                                        widget.session != null) &&
                                    (_model.section == LibrarySection.library ||
                                        _model.section == LibrarySection.source)
                                ? _SourceControls(
                                    model: _model,
                                    localLibrary: widget.localLibrary,
                                    session: widget.session,
                                    compact: phone,
                                  )
                                : null,
                          ),
                        },
                      ),
                    ],
                  ),
                ),
              ),
            );
            final ambientScope = AmbientBackdropScope.maybeOf(context);
            final showMainAmbient = ambientScope?.prefs.activeOnMain ?? false;
            final fullScreenMain = ambientScope?.fullScreenMain ?? false;
            final scaffold = Scaffold(
              key: _scaffold,
              backgroundColor: showMainAmbient ? Colors.transparent : null,
              resizeToAvoidBottomInset: !phone,
              endDrawer: phone || canPin
                  ? null
                  : Drawer(
                      width: 316,
                      backgroundColor: SonePalette.surface,
                      surfaceTintColor: Colors.transparent,
                      shape: const RoundedRectangleBorder(
                        borderRadius: BorderRadius.horizontal(
                          left: Radius.circular(SoneRadius.panel),
                        ),
                      ),
                      child: SafeArea(
                        child: ListenableBuilder(
                          listenable: _model,
                          builder: (context, _) => NowPlayingPanel(
                            model: _model,
                            tab: _panelTab,
                            onTabChanged: (tab) =>
                                setState(() => _panelTab = tab),
                            onClose: () =>
                                _scaffold.currentState?.closeEndDrawer(),
                          ),
                        ),
                      ),
                    ),
              onEndDrawerChanged: (open) => setState(() => _drawerOpen = open),
              body: SafeArea(
                maintainBottomViewPadding: phone,
                child: phone
                    // SafeArea only insets layout; clip translated chrome so
                    // a dismiss drag cannot paint into the system gesture bar.
                    ? ClipRect(child: _phone(library))
                    : _desktop(
                        library,
                        rail: rail,
                        canPin: canPin,
                        pinned: pinned,
                      ),
              ),
            );
            final surface = !showMainAmbient
                ? scaffold
                : ColoredBox(
                    color: SonePalette.background,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        ListenableBuilder(
                          listenable: _model,
                          builder: (context, _) {
                            final track = _model.current;
                            return SoneAmbientBackdrop(
                              placement: fullScreenMain
                                  ? AmbientBackdropPlacement.fullScreen
                                  : AmbientBackdropPlacement.mainScreen,
                              enabled: showMainAmbient,
                              demo: _model.demo,
                              artwork: track?.artwork,
                              localPath: track?.localPath,
                              title: track?.title ?? '',
                              artist: track?.artist ?? '',
                              album: track?.album ?? '',
                            );
                          },
                        ),
                        scaffold,
                      ],
                    ),
                  );
            return _withSyncOverlay(
              surface,
              phone: phone,
              phoneLibrary: phone ? widget.localLibrary : null,
              pinned: pinned,
            );
          },
        ),
      ),
    );
  }

  Widget _withSyncOverlay(
    Widget child, {
    required bool phone,
    required bool pinned,
    required LocalLibraryController? phoneLibrary,
  }) {
    Widget buildOverlay() => IncomingDropBadgeOverlay(
      controller: widget.lanSync,
      onRescan: phoneLibrary != null && phoneLibrary.folders.isNotEmpty
          ? phoneLibrary.rescan
          : null,
      rescanning: phoneLibrary?.scanning ?? false,
      rightInset: pinned ? 308 + SoneSpace.md * 2 : 0,
      showSyncStatus:
          (phone && _model.section != LibrarySection.source) ||
          (!phone &&
              _model.section != LibrarySection.search &&
              _model.section != LibrarySection.settings),
      child: child,
    );
    final listenables = <Listenable>[_model, ?phoneLibrary];
    return ListenableBuilder(
      listenable: Listenable.merge(listenables),
      builder: (context, _) => buildOverlay(),
    );
  }

  Widget _desktop(
    Widget library, {
    required bool rail,
    required bool canPin,
    required bool pinned,
  }) {
    return Padding(
      padding: const EdgeInsets.all(SoneSpace.md),
      child: Column(
        children: [
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  width: rail ? 72 : 232,
                  child: SoneSurface(
                    child: FocusTraversalGroup(
                      child: ListenableBuilder(
                        listenable: _model,
                        builder: (context, _) => _Sidebar(
                          model: _model,
                          localLibrary: widget.localLibrary,
                          rail: rail,
                          onNavigate: _switchTo,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: SoneSpace.md),
                Expanded(child: SoneSurface(child: library)),
                if (pinned) ...[
                  const SizedBox(width: SoneSpace.md),
                  SizedBox(
                    width: 308,
                    child: FocusTraversalGroup(
                      child: ListenableBuilder(
                        listenable: _model,
                        builder: (context, _) => NowPlayingPanel(
                          model: _model,
                          tab: _panelTab,
                          onTabChanged: (tab) =>
                              setState(() => _panelTab = tab),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: SoneSpace.md),
          FocusTraversalGroup(
            child: ListenableBuilder(
              listenable: _model,
              builder: (context, _) => DesktopPlayerBar(
                model: _model,
                queueVisible: canPin ? pinned : _drawerOpen,
                panelTab: _panelTab,
                onShowQueue: () => _selectPanelTab(
                  NowPlayingPanelTab.queue,
                  canPin: canPin,
                  toggleIfActive: true,
                ),
                onShowLyrics: () => _selectPanelTab(
                  NowPlayingPanelTab.lyrics,
                  canPin: canPin,
                  toggleIfActive: true,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _phone(Widget library) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        key: _phoneHeader,
        padding: const EdgeInsets.fromLTRB(
          SoneSpace.lg,
          SoneSpace.md,
          SoneSpace.lg,
          SoneSpace.sm,
        ),
        child: ListenableBuilder(
          listenable: Listenable.merge([
            _model,
            ?widget.localLibrary,
            ?widget.session,
            ?widget.lanSync,
          ]),
          builder: (context, _) {
            final l10n = AppLocalizations.of(context);
            final local = widget.localLibrary;
            final tg = widget.session;
            final selectedChat = tg?.selectedChat;
            final telegramReady = tg != null && tg.stage == SessionStage.ready;
            final showLibraryActions = _model.section == LibrarySection.source;
            const actionSize = 40.0;
            return ConstrainedBox(
              constraints: const BoxConstraints(minHeight: actionSize),
              child: Row(
                children: [
                  const _Wordmark(compact: true),
                  const Spacer(),
                  if (showLibraryActions && local != null)
                    SoneIconButton(
                      icon: Icons.create_new_folder_outlined,
                      tooltip: l10n.addFolder,
                      onPressed: () => showAddLocalFolderDialog(context, local),
                      size: actionSize,
                      iconSize: 20,
                    ),
                  if (showLibraryActions &&
                      telegramReady &&
                      selectedChat != null &&
                      !tg.syncFailed)
                    SoneIconButton(
                      icon: Icons.sync_rounded,
                      tooltip: l10n.syncLibrary,
                      onPressed: tg.syncing ? null : tg.sync,
                      spinning: tg.syncing,
                      size: actionSize,
                      iconSize: 20,
                    ),
                  if (_model.demo &&
                      _model.section != LibrarySection.source &&
                      !(widget.lanSync?.bannerStatus.isVisible ?? false) &&
                      !(widget.lanSync?.pendingTrackOffers.isNotEmpty ??
                          false)) ...[
                    const SizedBox(width: SoneSpace.xs),
                    const _DemoLabel(),
                  ],
                ],
              ),
            );
          },
        ),
      ),
      Expanded(
        child: Builder(
          builder: (context) {
            final routeActive = ModalRoute.isCurrentOf(context) ?? true;
            final keyboardInsetTarget = routeActive
                ? math.max(
                    0.0,
                    MediaQuery.viewInsetsOf(context).bottom -
                        MediaQuery.viewPaddingOf(context).bottom,
                  )
                : 0.0;
            return TweenAnimationBuilder<double>(
              tween: Tween(end: keyboardInsetTarget),
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              builder: (context, keyboardInset, _) => CustomMultiChildLayout(
                delegate: _PhoneBodyLayout(keyboardInset: keyboardInset),
                children: [
                  LayoutId(
                    id: _PhoneBodySlot.library,
                    child: ClipRect(
                      key: const ValueKey('phone-library-viewport'),
                      child: library,
                    ),
                  ),
                  LayoutId(
                    id: _PhoneBodySlot.player,
                    child: ListenableBuilder(
                      listenable: _model,
                      builder: (context, _) => MiniPlayerReveal(
                        visible: _model.miniPlayerVisible,
                        child: MiniPlayer(
                          key: const ValueKey('floating-mini-player'),
                          model: _model,
                          onOpen: _openNowPlaying,
                        ),
                      ),
                    ),
                  ),
                  // Declared after the player so a downward swipe tucks the
                  // card behind the navigation instead of over it.
                  LayoutId(
                    id: _PhoneBodySlot.navigation,
                    child: SoneKeyboardVisibility(
                      key: const ValueKey('phone-navigation'),
                      child: ListenableBuilder(
                        listenable: _model,
                        builder: (context, _) => FocusTraversalGroup(
                          child: _BottomNavigation(
                            model: _model,
                            onNavigate: _switchTo,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    ],
  );
}

enum _PhoneBodySlot { library, navigation, player }

/// Keep bottom chrome anchored while only the usable scroll viewport follows
/// the IME. The navigation's measured height also works with large text.
final class _PhoneBodyLayout extends MultiChildLayoutDelegate {
  _PhoneBodyLayout({required this.keyboardInset});

  final double keyboardInset;

  @override
  void performLayout(Size size) {
    final navigation = layoutChild(
      _PhoneBodySlot.navigation,
      BoxConstraints.tightFor(width: size.width),
    );
    positionChild(
      _PhoneBodySlot.navigation,
      Offset(0, size.height - navigation.height),
    );
    layoutChild(
      _PhoneBodySlot.library,
      BoxConstraints.tight(
        Size(
          size.width,
          math.max(
            0.0,
            size.height - math.max(navigation.height, keyboardInset),
          ),
        ),
      ),
    );
    positionChild(_PhoneBodySlot.library, Offset.zero);
    final player = layoutChild(
      _PhoneBodySlot.player,
      BoxConstraints.tightFor(
        width: math.max(0.0, size.width - 2 * SoneSpace.md),
      ),
    );
    positionChild(
      _PhoneBodySlot.player,
      Offset(
        SoneSpace.md,
        size.height - navigation.height - SoneSpace.sm - player.height,
      ),
    );
  }

  @override
  bool shouldRelayout(_PhoneBodyLayout oldDelegate) =>
      keyboardInset != oldDelegate.keyboardInset;
}

final class _UnsupportedPlatform extends StatelessWidget {
  const _UnsupportedPlatform();

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(SoneSpace.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const _Wordmark(),
              const SizedBox(height: SoneSpace.lg),
              Text(
                AppLocalizations.of(context).playbackLinuxOnly,
                textAlign: TextAlign.center,
                style: SoneType.metadata,
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

final class _LibraryRefresh extends StatelessWidget {
  const _LibraryRefresh({
    required this.localLibrary,
    required this.session,
    required this.compact,
    required this.showActions,
  });

  final LocalLibraryController? localLibrary;
  final MusicSession? session;
  final bool compact, showActions;

  @override
  Widget build(BuildContext context) {
    final local = localLibrary;
    final tg = session;
    final l10n = AppLocalizations.of(context);
    final size = compact ? 44.0 : 32.0;
    return ListenableBuilder(
      listenable: Listenable.merge([?local, ?tg]),
      builder: (context, _) {
        final hasLocal = local != null && local.folders.isNotEmpty;
        final hasTelegram =
            tg != null &&
            tg.stage == SessionStage.ready &&
            tg.selectedChat != null;
        if (!hasLocal && !hasTelegram) return const SizedBox.shrink();
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (showActions && hasTelegram && !tg.syncFailed)
              SoneIconButton(
                icon: Icons.sync_rounded,
                tooltip: l10n.syncLibrary,
                onPressed: tg.syncing ? null : tg.sync,
                spinning: tg.syncing,
                size: size,
                iconSize: 18,
              ),
            _InlineScanStatus(
              scanning:
                  (hasLocal && local.scanning) || (hasTelegram && tg.syncing),
            ),
          ],
        );
      },
    );
  }
}

final class _InlineScanStatus extends StatelessWidget {
  const _InlineScanStatus({required this.scanning});

  final bool scanning;

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

final class _SourceControls extends StatelessWidget {
  const _SourceControls({
    required this.model,
    required this.localLibrary,
    required this.session,
    this.compact = false,
  });

  final ShellController model;
  final LocalLibraryController? localLibrary;
  final MusicSession? session;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final listenables = <Listenable>[model, ?localLibrary, ?session];
    return ListenableBuilder(
      listenable: Listenable.merge(listenables),
      builder: (context, _) => _buildControls(context),
    );
  }

  Widget _buildControls(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final local = localLibrary;
    final tg = session;
    final selectedChat = tg?.selectedChat;
    final currentLocalFolder = model.section == LibrarySection.source
        ? model.localFolderForSource(model.sectionValue ?? '')
        : null;
    final telegramReady = tg != null && tg.stage == SessionStage.ready;
    final hasLocalNotice = local?.error != null;
    final hasTelegramNotice = telegramReady && tg.syncFailed;
    final showDesktopActions =
        !compact && model.section == LibrarySection.source;

    final actions = <Widget>[
      if (showDesktopActions && local != null)
        TextButton.icon(
          onPressed: () => showAddLocalFolderDialog(context, local),
          icon: const Icon(Icons.create_new_folder_outlined, size: 18),
          label: Text(l10n.addFolder),
        ),
      if (local != null &&
          currentLocalFolder != null &&
          !local.isTransferredFolder(currentLocalFolder.path))
        TextButton.icon(
          onPressed: () =>
              unawaited(local.removeFolder(currentLocalFolder.path)),
          icon: const Icon(Icons.delete_outline_rounded, size: 18),
          label: Text(l10n.removeFolder),
        ),
      if (showDesktopActions && tg != null)
        if (telegramReady) ...[
          TextButton.icon(
            onPressed: () => showTelegramSources(context, tg),
            icon: const Icon(Icons.forum_outlined, size: 18),
            label: Text(l10n.chooseTelegramChat),
          ),
          if (selectedChat != null && !tg.syncFailed)
            SoneIconButton(
              icon: Icons.sync_rounded,
              tooltip: l10n.syncLibrary,
              onPressed: tg.syncing ? null : tg.sync,
              spinning: tg.syncing,
              size: 40,
              iconSize: 20,
            ),
        ] else
          TextButton.icon(
            onPressed: tg.stage == SessionStage.signingOut
                ? null
                : () => showTelegramConnectDialog(context, tg),
            icon: const Icon(Icons.chat_bubble_outline_rounded, size: 18),
            label: Text(l10n.connectTelegram),
          ),
    ];

    if (actions.isEmpty && !hasLocalNotice && !hasTelegramNotice) {
      return const SizedBox.shrink();
    }

    return Padding(
      padding: const EdgeInsets.only(top: SoneSpace.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (actions.isNotEmpty)
            Wrap(
              spacing: SoneSpace.sm,
              runSpacing: SoneSpace.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: actions,
            ),
          if (hasLocalNotice) LocalScanError(localLibrary: local!),
          if (hasTelegramNotice) TelegramSyncError(session: tg),
        ],
      ),
    );
  }
}

typedef _Navigate = void Function(LibrarySection section, [String? value]);

const _destinations = [
  (LibrarySection.library, Icons.library_music_outlined),
  (LibrarySection.favorites, Icons.favorite_border_rounded),
  (LibrarySection.search, Icons.search_rounded),
];

bool _matches(
  ShellController model,
  LibrarySection destination, [
  String? value,
]) =>
    model.section == destination && model.sectionValue == value ||
    destination == LibrarySection.library &&
        (model.section == LibrarySection.album ||
            model.section == LibrarySection.artist);

final class _Sidebar extends StatelessWidget {
  const _Sidebar({
    required this.model,
    required this.localLibrary,
    required this.rail,
    required this.onNavigate,
  });
  final ShellController model;
  final LocalLibraryController? localLibrary;
  final bool rail;
  final _Navigate onNavigate;

  Widget _header() {
    final local = localLibrary;
    if (local == null) return _Wordmark(iconOnly: rail);
    return ListenableBuilder(
      listenable: local,
      builder: (context, _) {
        if (local.folders.isEmpty) return _Wordmark(iconOnly: rail);
        final rescan = SoneIconButton(
          key: const ValueKey('sidebar-rescan-button'),
          icon: Icons.refresh_rounded,
          tooltip: AppLocalizations.of(context).rescanFolders,
          onPressed: local.scanning ? null : local.rescan,
          spinning: local.scanning,
          size: 36,
          iconSize: 20,
        );
        if (rail) {
          return Column(
            spacing: SoneSpace.sm,
            children: [const _Wordmark(iconOnly: true), rescan],
          );
        }
        return Row(
          spacing: SoneSpace.sm,
          children: [
            const Expanded(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: _Wordmark(),
              ),
            ),
            rescan,
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: EdgeInsets.fromLTRB(
          rail ? SoneSpace.sm : SoneSpace.xl,
          SoneSpace.xl,
          rail ? SoneSpace.sm : SoneSpace.lg,
          SoneSpace.lg,
        ),
        child: _header(),
      ),
      Expanded(
        child: ListView(
          key: const PageStorageKey('sidebar'),
          padding: EdgeInsets.symmetric(
            horizontal: rail ? SoneSpace.md : SoneSpace.sm,
          ),
          children: [
            for (final (section, icon) in _destinations)
              _NavRow(
                label: sectionTitle(
                  AppLocalizations.of(context),
                  section,
                  null,
                ),
                icon: icon,
                selected: _matches(model, section),
                iconOnly: rail,
                onTap: () => onNavigate(section),
              ),
            if (rail) ...[
              if (model.sources.isNotEmpty || model.playlists.isNotEmpty) ...[
                const Divider(height: SoneSpace.xl),
                _CollectionsMenu(
                  model: model,
                  onNavigate: onNavigate,
                  compact: false,
                ),
              ],
            ] else ...[
              if (model.sources.isNotEmpty) ...[
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: SoneSpace.lg),
                  child: Divider(height: SoneSpace.xl),
                ),
                _NavCaption(AppLocalizations.of(context).sources),
                for (final name in model.sources)
                  _NavRow(
                    label: sourceName(
                      AppLocalizations.of(context),
                      name,
                      model,
                    ),
                    icon: model.isLocalSource(name)
                        ? Icons.folder_outlined
                        : model.selectedChat?.id.toString() == name &&
                              model.selectedChat?.isSavedMessages == true
                        ? Icons.bookmark_border_rounded
                        : name == model.sources.first && model.demo
                        ? Icons.bookmark_border_rounded
                        : Icons.forum_outlined,
                    selected: _matches(model, LibrarySection.source, name),
                    onTap: () => onNavigate(LibrarySection.source, name),
                  ),
              ],
              if (model.canManagePlaylists || model.playlists.isNotEmpty) ...[
                const SizedBox(height: SoneSpace.lg),
                Row(
                  children: [
                    Expanded(
                      child: _NavCaption(
                        AppLocalizations.of(context).playlists,
                      ),
                    ),
                    if (model.canManagePlaylists)
                      SoneIconButton(
                        icon: Icons.add_rounded,
                        tooltip: AppLocalizations.of(context).createPlaylist,
                        onPressed: () =>
                            unawaited(showCreatePlaylistDialog(context, model)),
                        size: 30,
                        iconSize: 18,
                      ),
                  ],
                ),
                for (final name in model.playlists)
                  _NavRow(
                    label: playlistName(
                      AppLocalizations.of(context),
                      name,
                      model,
                    ),
                    icon: Icons.queue_music_rounded,
                    selected: _matches(model, LibrarySection.playlist, name),
                    onTap: () => onNavigate(LibrarySection.playlist, name),
                  ),
              ],
            ],
          ],
        ),
      ),
      Padding(
        padding: EdgeInsets.symmetric(
          horizontal: rail ? SoneSpace.md : SoneSpace.sm,
          vertical: SoneSpace.sm,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Divider(height: SoneSpace.md),
            _NavRow(
              label: AppLocalizations.of(context).settings,
              icon: Icons.settings_outlined,
              selected: _matches(model, LibrarySection.settings),
              iconOnly: rail,
              onTap: () => onNavigate(LibrarySection.settings),
            ),
          ],
        ),
      ),
      if (model.demo)
        Padding(
          padding: EdgeInsets.fromLTRB(
            rail ? SoneSpace.sm : SoneSpace.lg,
            SoneSpace.sm,
            rail ? SoneSpace.sm : SoneSpace.lg,
            SoneSpace.md,
          ),
          child: Center(child: _DemoLabel(iconOnly: rail)),
        ),
    ],
  );
}

final class _NavCaption extends StatelessWidget {
  const _NavCaption(this.label);
  final String label;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(
      SoneSpace.lg,
      SoneSpace.xs,
      SoneSpace.sm,
      SoneSpace.sm,
    ),
    child: Text(label, style: SoneType.eyebrow),
  );
}

final class _NavRow extends StatefulWidget {
  const _NavRow({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
    this.iconOnly = false,
  });
  final String label;
  final IconData icon;
  final bool selected, iconOnly;
  final VoidCallback onTap;

  @override
  State<_NavRow> createState() => _NavRowState();
}

final class _NavRowState extends State<_NavRow> {
  bool _pressed = false;

  void _setPressed(bool value) {
    if (_pressed == value || !mounted) return;
    setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final palette = SonePalette.of(context);
    final selected = widget.selected;
    final iconOnly = widget.iconOnly;
    final color = selected ? palette.accent : SonePalette.muted;
    final glyph = Icon(widget.icon, size: 19, color: color);
    const shape = BorderRadius.all(Radius.circular(SoneRadius.control));
    return Semantics(
      selected: selected,
      button: true,
      label: widget.label,
      child: Tooltip(
        message: iconOnly ? widget.label : '',
        excludeFromSemantics: true,
        child: Padding(
          padding: const EdgeInsets.only(bottom: SoneSpace.xs / 2),
          child: SonePressScale(
            pressed: _pressed,
            scale: 0.975,
            child: Material(
              color: selected ? palette.selected : Colors.transparent,
              borderRadius: shape,
              child: InkWell(
                onTap: widget.onTap,
                onHighlightChanged: _setPressed,
                borderRadius: shape,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 40),
                  child: iconOnly
                      ? Center(child: glyph)
                      : Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: SoneSpace.md,
                          ),
                          child: Row(
                            children: [
                              glyph,
                              const SizedBox(width: SoneSpace.md),
                              Expanded(
                                child: ExcludeSemantics(
                                  child: Text(
                                    widget.label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: SoneType.body.copyWith(
                                      color: selected
                                          ? SonePalette.foreground
                                          : color,
                                      fontWeight: selected
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

const _phoneDestinations = [
  (LibrarySection.library, Icons.library_music_outlined),
  (LibrarySection.favorites, Icons.favorite_border_rounded),
  (LibrarySection.search, Icons.search_rounded),
  (LibrarySection.settings, Icons.settings_outlined),
];

final class _BottomNavigation extends StatelessWidget {
  const _BottomNavigation({required this.model, required this.onNavigate});
  final ShellController model;
  final _Navigate onNavigate;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final ambientMode = AmbientBackdropScope.of(context);
    return Material(
      color: ambientMode == AmbientBackdropMode.fullScreen
          ? SonePalette.background.withValues(alpha: 0.72)
          : SonePalette.background,
      child: DecoratedBox(
        decoration: const BoxDecoration(
          border: Border(top: BorderSide(color: SonePalette.border)),
        ),
        child: Row(
          children: [
            for (final (section, icon) in _phoneDestinations)
              Expanded(
                child: _BottomNavTab(
                  icon: icon,
                  text: section == LibrarySection.library
                      ? l10n.library
                      : sectionTitle(l10n, section, null),
                  selected: _matches(model, section),
                  onTap: () => onNavigate(section),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

final class _BottomNavTab extends StatefulWidget {
  const _BottomNavTab({
    required this.icon,
    required this.text,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String text;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_BottomNavTab> createState() => _BottomNavTabState();
}

final class _BottomNavTabState extends State<_BottomNavTab> {
  bool _pressed = false;

  void _setPressed(bool value) {
    if (_pressed == value || !mounted) return;
    setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: widget.selected,
      child: SonePressScale(
        pressed: _pressed,
        scale: 0.94,
        child: InkWell(
          onTap: widget.onTap,
          onHighlightChanged: _setPressed,
          borderRadius: const BorderRadius.all(
            Radius.circular(SoneRadius.control),
          ),
          child: _TabLabel(
            icon: widget.icon,
            text: widget.text,
            selected: widget.selected,
          ),
        ),
      ),
    );
  }
}

final class _TabLabel extends StatelessWidget {
  const _TabLabel({
    required this.icon,
    required this.text,
    required this.selected,
  });
  final IconData icon;
  final String text;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final color = selected ? SonePalette.of(context).accent : SonePalette.muted;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 58),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: color, size: 22),
          const SizedBox(height: SoneSpace.xs),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: SoneSpace.xs),
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: SoneType.eyebrow.copyWith(
                color: color,
                letterSpacing: 0,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

typedef _Collection = (LibrarySection, String?);

final class _CollectionsMenu extends StatelessWidget {
  const _CollectionsMenu({
    required this.model,
    required this.onNavigate,
    required this.compact,
  });
  final ShellController model;
  final _Navigate onNavigate;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final active =
        model.section == LibrarySection.source ||
        model.section == LibrarySection.playlist;
    return PopupMenuButton<_Collection>(
      position: PopupMenuPosition.over,
      tooltip: l10n.collectionsAndSources,
      onSelected: (choice) => onNavigate(choice.$1, choice.$2),
      itemBuilder: (_) => [
        for (final source in model.sources)
          PopupMenuItem(
            value: (LibrarySection.source, source),
            child: Text(sourceName(l10n, source, model)),
          ),
        if (model.playlists.isNotEmpty && model.sources.isNotEmpty)
          const PopupMenuDivider(),
        for (final playlist in model.playlists)
          PopupMenuItem(
            value: (LibrarySection.playlist, playlist),
            child: Text(playlistName(l10n, playlist, model)),
          ),
      ],
      child: compact
          ? _TabLabel(
              icon: Icons.grid_view_rounded,
              text: l10n.collections,
              selected: active,
            )
          : SizedBox(
              height: 42,
              child: Icon(
                Icons.grid_view_rounded,
                size: 19,
                color: active
                    ? SonePalette.of(context).accent
                    : SonePalette.muted,
              ),
            ),
    );
  }
}

final class _Wordmark extends StatelessWidget {
  const _Wordmark({this.iconOnly = false, this.compact = false});
  final bool iconOnly, compact;

  @override
  Widget build(BuildContext context) => Semantics(
    label: 'Sone',
    excludeSemantics: true,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: iconOnly
          ? MainAxisAlignment.center
          : MainAxisAlignment.start,
      children: [
        const SoneMark(),
        if (!iconOnly) ...[
          const SizedBox(width: SoneSpace.md),
          Text(
            'Sone',
            style: compact
                ? SoneType.wordmark.copyWith(fontSize: 22)
                : SoneType.wordmark,
          ),
        ],
      ],
    ),
  );
}

final class _DemoLabel extends StatelessWidget {
  const _DemoLabel({this.iconOnly = false});
  final bool iconOnly;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: AppLocalizations.of(context).demoTooltip,
    child: DecoratedBox(
      decoration: const BoxDecoration(
        color: SonePalette.elevated,
        borderRadius: BorderRadius.all(Radius.circular(SoneRadius.artwork)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: SoneSpace.sm,
          vertical: SoneSpace.xs + 2,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.science_outlined,
              size: 13,
              color: SonePalette.muted,
            ),
            if (!iconOnly) ...[
              const SizedBox(width: SoneSpace.xs),
              Text(
                AppLocalizations.of(context).demoBadge,
                style: SoneType.eyebrow.copyWith(
                  color: SonePalette.muted,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ],
        ),
      ),
    ),
  );
}
