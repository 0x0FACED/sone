import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../l10n/generated/app_localizations.dart';
import '../artist_parser.dart';
import 'artwork.dart';
import 'components.dart';
import 'design.dart';
import 'duplicates_sheet.dart';
import 'lan_sync_drop_ui.dart';
import 'model.dart';
import 'playlist_view.dart';
import 'player_view.dart';
import 'shell_labels.dart';
import 'track_editor_sheet.dart';

/// Holds the wash through the first third, then eases out over a long tail so
/// neither edge of the phone's top fade reads as a line.
const _topFadeStops = <double>[0, 0.32, 0.66, 1];

final class LibraryView extends StatefulWidget {
  const LibraryView({
    required this.model,
    required this.compact,
    this.searchFocus,
    this.titleActions,
    this.sourceControls,
    this.underlayHeaderHeight,
    super.key,
  }) : _group = null;

  const LibraryView._group({
    required this.model,
    required LibrarySection section,
    required String value,
  }) : compact = true,
       searchFocus = null,
       titleActions = null,
       sourceControls = null,
       underlayHeaderHeight = null,
       _group = (section, value);

  final ShellController model;
  final bool compact;
  final FocusNode? searchFocus;
  final Widget? titleActions;
  final Widget? sourceControls;
  final double Function()? underlayHeaderHeight;
  final (LibrarySection, String)? _group;

  @override
  State<LibraryView> createState() => _LibraryViewState();
}

class _LibraryViewState extends State<LibraryView> {
  static final _compactHeadline = SoneType.headline.copyWith(fontSize: 25);

  ({LibrarySection section, String? value, CollectionMode mode})? _returnTo;
  List<ShellTrack>? _groupedTracks;
  CollectionMode? _groupedMode;
  List<_TrackGroup> _groups = const [];
  late final _searchText = TextEditingController(text: widget.model.query);
  final _inlineSearchKey = GlobalKey();
  FocusNode? _ownedSearchFocus;
  FocusNode? _listenedFocus;
  double _searchTriggerOffset = 180;
  double _lastScrollPixels = 0;
  DateTime? _lastQueryEditAt;
  bool _floatingSearch = false;
  bool _scrolledFromTop = false;
  int _prewarmEpoch = 0;
  List<ShellTrack>? _prewarmTracks;
  bool? _prewarmCompact;
  Object? _prewarmResolver;
  double? _prewarmDpr;
  final _selectionFocus = FocusNode(debugLabel: 'Local library selection');
  final _selectedTracks = <Object, ShellTrack>{};
  bool _selectionMode = false;
  bool _deletionPending = false;
  bool _deletingFiles = false;
  int _selectionGeneration = 0;
  (LibrarySection, String?, CollectionMode, String)? _selectionScope;
  late final _detailScrollController = widget._group == null
      ? null
      : ScrollController();

  LibrarySection get _section => widget._group?.$1 ?? widget.model.section;
  String? get _sectionValue => widget._group?.$2 ?? widget.model.sectionValue;
  List<ShellTrack> get _tracks => switch (widget._group) {
    (final section, final value) => widget.model.tracksInGroup(section, value),
    null => widget.model.visibleTracks,
  };

  (LibrarySection, String?, CollectionMode, String) get _currentScope => (
    _section,
    _sectionValue,
    widget._group == null ? widget.model.mode : CollectionMode.tracks,
    widget._group == null ? widget.model.query : '',
  );

  void _startSelection(ShellTrack track) {
    if (_deletionPending) return;
    ScaffoldMessenger.maybeOf(context)?.clearSnackBars();
    setState(() {
      _selectionMode = true;
      _selectionScope = _currentScope;
      _selectedTracks[track.id] = track;
    });
    _selectionFocus.requestFocus();
  }

  void _toggleSelection(ShellTrack track) {
    if (_deletionPending) return;
    setState(() {
      if (_selectedTracks.remove(track.id) == null) {
        _selectedTracks[track.id] = track;
      }
    });
  }

  void _cancelSelection() {
    setState(() {
      _selectionGeneration++;
      _selectionMode = false;
      _selectionScope = null;
      _selectedTracks.clear();
    });
  }

  List<ShellTrack> _orderedSelected() {
    final visible = [
      for (final track in _tracks)
        if (_selectedTracks.containsKey(track.id)) track,
    ];
    return visible.isNotEmpty ? visible : _selectedTracks.values.toList();
  }

  void _enqueueSelected({required bool playNext}) {
    if (_deletionPending || _selectedTracks.isEmpty) return;
    final tracks = _orderedSelected();
    final message = AppLocalizations.of(
      context,
    ).addedTracksToQueue(tracks.length);
    _cancelSelection();
    widget.model.addTracksToQueue(tracks, playNext: playNext);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  void _toggleSelectedFavorites() {
    if (_deletionPending || _selectedTracks.isEmpty) return;
    final tracks = _orderedSelected();
    final allFavorite = tracks.every(widget.model.isFavorite);
    _cancelSelection();
    widget.model.setTracksFavorite(tracks, !allFavorite);
  }

  Future<void> _addSelectedToPlaylist() async {
    if (_deletionPending || _selectedTracks.isEmpty) return;
    final tracks = _orderedSelected();
    final l10n = AppLocalizations.of(context);
    final playlistId = await showAddTracksToPlaylistSheet(
      context,
      widget.model,
      tracks,
    );
    if (!mounted || playlistId == null) return;
    _cancelSelection();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          l10n.addedTracksToPlaylist(
            tracks.length,
            playlistName(l10n, playlistId, widget.model),
          ),
        ),
      ),
    );
  }

  Future<void> _editSelectedTracks() async {
    if (_deletionPending || _selectedTracks.isEmpty) return;
    final editable = _orderedSelected()
        .where(widget.model.canEditTrack)
        .toList(growable: false);
    if (editable.isEmpty) return;
    final saved = await showBatchTrackEditor(context, widget.model, editable);
    if (mounted && saved) _cancelSelection();
  }

  void _removeSelectedFromPlaylist() {
    final playlistId = _section == LibrarySection.playlist
        ? _sectionValue
        : null;
    if (_deletionPending || playlistId == null || _selectedTracks.isEmpty) {
      return;
    }
    final tracks = _orderedSelected();
    _cancelSelection();
    widget.model.removeTracksFromPlaylist(playlistId, tracks);
  }

  Set<String> _removablePaths() => {
    for (final track in _selectedTracks.values)
      if (widget.model.canRemoveLocalTrack(track)) track.localPath!,
  };

  void _removeSelectedTracks() {
    final paths = _removablePaths();
    if (_deletionPending || paths.isEmpty) return;
    final message = AppLocalizations.of(
      context,
    ).localTracksRemoved(paths.length);
    _cancelSelection();
    widget.model.removeLocalTracks(paths);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _deleteSelectedTracks() async {
    final paths = _removablePaths();
    if (_deletionPending || paths.isEmpty) return;
    final model = widget.model;
    final selectedIds = {
      for (final entry in _selectedTracks.entries)
        if (model.canRemoveLocalTrack(entry.value)) entry.key,
    };
    final generation = _selectionGeneration;
    final l10n = AppLocalizations.of(context);
    setState(() => _deletionPending = true);
    var answered = false;
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        requestFocus: true,
        builder: (dialogContext) {
          void answer(bool value) {
            if (answered) return;
            answered = true;
            Navigator.of(dialogContext).pop(value);
          }

          return AlertDialog(
            key: const ValueKey('delete-local-files-confirmation'),
            title: Text(l10n.deleteLocalFilesTitle(paths.length)),
            content: Text(l10n.deleteLocalFilesWarning),
            actions: [
              TextButton(
                key: const ValueKey('cancel-delete-local-files'),
                autofocus: true,
                style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                onPressed: () => answer(false),
                child: Text(l10n.cancelAction),
              ),
              TextButton(
                key: const ValueKey('confirm-delete-local-files'),
                onPressed: () => answer(true),
                style: TextButton.styleFrom(
                  foregroundColor: Theme.of(dialogContext).colorScheme.error,
                  minimumSize: const Size(48, 48),
                ),
                child: Text(l10n.deleteFromDevice),
              ),
            ],
          );
        },
      );
      if (!mounted ||
          confirmed != true ||
          !identical(model, widget.model) ||
          !_selectionMode ||
          generation != _selectionGeneration ||
          !selectedIds.every(_selectedTracks.containsKey)) {
        return;
      }
      setState(() => _deletingFiles = true);
      ({int deleted, int failed})? result;
      try {
        result = await model.deleteLocalFiles(paths);
      } catch (_) {
        // A failed operation must never be presented as successful deletion.
      }
      if (!mounted || !identical(model, widget.model)) return;
      if (generation == _selectionGeneration && _selectionMode) {
        final visibleById = {for (final track in _tracks) track.id: track};
        setState(() {
          _selectedTracks.removeWhere((id, _) => !visibleById.containsKey(id));
        });
        if (_selectedTracks.isEmpty) _cancelSelection();
      }
      final message = result == null
          ? l10n.localFilesDeleteError
          : [
              if (result.deleted > 0) l10n.localFilesDeleted(result.deleted),
              if (result.failed > 0) l10n.localFilesDeleteFailed(result.failed),
            ].join(' ');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(message),
          duration: Duration(
            seconds: result == null || result.failed > 0 ? 8 : 4,
          ),
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _deletionPending = false;
          _deletingFiles = false;
        });
      }
    }
  }

  FocusNode get _searchFocus =>
      widget.searchFocus ??
      (_ownedSearchFocus ??= FocusNode(debugLabel: 'Library search'));

  @override
  void initState() {
    super.initState();
    if (widget._group == null) {
      _attachFocusListener();
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _measureSearchOffset(),
      );
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scheduleArtworkPrewarm();
  }

  @override
  void didUpdateWidget(covariant LibraryView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_selectionMode) {
      if (oldWidget.model != widget.model || _selectionScope != _currentScope) {
        _selectionGeneration++;
        _selectionMode = false;
        _selectionScope = null;
        _selectedTracks.clear();
      } else {
        final visibleById = {for (final track in _tracks) track.id: track};
        _selectedTracks.removeWhere((id, _) => !visibleById.containsKey(id));
        for (final id in _selectedTracks.keys.toList(growable: false)) {
          _selectedTracks[id] = visibleById[id]!;
        }
      }
    }
    _scheduleArtworkPrewarm();
    if (widget._group != null) return;
    if (oldWidget.searchFocus != widget.searchFocus) {
      _attachFocusListener();
    }
    if (_section != LibrarySection.library) {
      _floatingSearch = false;
      _scrolledFromTop = false;
      _lastScrollPixels = 0;
    } else {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _measureSearchOffset(),
      );
    }
    final query = widget.model.query;
    if (query != _searchText.text) {
      _searchText.value = TextEditingValue(
        text: query,
        selection: TextSelection.collapsed(offset: query.length),
      );
    }
  }

  void _attachFocusListener() {
    final target = _searchFocus;
    if (identical(_listenedFocus, target)) return;
    _listenedFocus?.removeListener(_onSearchFocusChanged);
    _listenedFocus = target..addListener(_onSearchFocusChanged);
  }

  void _onSearchFocusChanged() {
    if (!mounted || _searchFocus.hasFocus || !_floatingSearch) return;
    _updateFloatingSearch(_lastScrollPixels);
  }

  void _onQueryChanged(String value) {
    _lastQueryEditAt = DateTime.now();
    widget.model.setQuery(value);
  }

  void _measureSearchOffset() {
    if (!mounted || _section != LibrarySection.library) return;
    if (_lastScrollPixels > 1) return;
    final viewBox = context.findRenderObject() as RenderBox?;
    final searchBox =
        _inlineSearchKey.currentContext?.findRenderObject() as RenderBox?;
    if (viewBox == null ||
        !viewBox.attached ||
        searchBox == null ||
        !searchBox.attached ||
        !searchBox.hasSize) {
      return;
    }
    final dy = searchBox.localToGlobal(Offset.zero, ancestor: viewBox).dy;
    final trigger = (dy + searchBox.size.height - 6).clamp(80.0, 480.0);
    if ((trigger - _searchTriggerOffset).abs() > 2) {
      _searchTriggerOffset = trigger;
    }
  }

  void _updateFloatingSearch(double scrollPixels, {bool userDragged = false}) {
    if (!mounted) return;
    _lastScrollPixels = scrollPixels;
    if (_section != LibrarySection.library) {
      if (_floatingSearch) setState(() => _floatingSearch = false);
      return;
    }
    final recentlyEdited =
        _lastQueryEditAt != null &&
        DateTime.now().difference(_lastQueryEditAt!) <
            const Duration(milliseconds: 350);
    final keepForTyping =
        _searchFocus.hasFocus && recentlyEdited && !userDragged;
    final nextScrolled = scrollPixels > 4;
    final nextFloating = _floatingSearch
        ? scrollPixels >= _searchTriggerOffset - 16 || keepForTyping
        : scrollPixels >= _searchTriggerOffset;
    if (nextFloating != _floatingSearch || nextScrolled != _scrolledFromTop) {
      if (!nextFloating && _searchFocus.hasFocus) {
        _searchFocus.unfocus();
      }
      setState(() {
        _scrolledFromTop = nextScrolled;
        _floatingSearch = nextFloating;
      });
    }
  }

  void _scheduleArtworkPrewarm() {
    final tracks = _tracks;
    final compact = widget.compact;
    final resolver = TrackArtworkScope.maybeOf(context);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    if (identical(tracks, _prewarmTracks) &&
        compact == _prewarmCompact &&
        identical(resolver, _prewarmResolver) &&
        dpr == _prewarmDpr) {
      return;
    }
    _prewarmTracks = tracks;
    _prewarmCompact = compact;
    _prewarmResolver = resolver;
    _prewarmDpr = dpr;
    final epoch = ++_prewarmEpoch;
    if (tracks.isEmpty) return;
    final entries = <ArtworkWarmupEntry>[
      for (final track in tracks)
        (
          localPath: track.localPath,
          title: track.title,
          artist: track.artist,
          album: track.album,
        ),
    ];
    final size = compact ? 44.0 : 40.0;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || epoch != _prewarmEpoch) return;
      unawaited(
        prewarmTrackArtworkList(
          context,
          tracks: entries,
          size: size,
          shouldContinue: () => mounted && epoch == _prewarmEpoch,
        ),
      );
    });
  }

  @override
  void dispose() {
    _prewarmEpoch++;
    _listenedFocus?.removeListener(_onSearchFocusChanged);
    _ownedSearchFocus?.dispose();
    if (widget._group == null) _searchText.dispose();
    _selectionFocus.dispose();
    _detailScrollController?.dispose();
    super.dispose();
  }

  void _openGroup(CollectionMode mode, _TrackGroup group) {
    final model = widget.model;
    final section = mode == CollectionMode.albums
        ? LibrarySection.album
        : LibrarySection.artist;
    if (widget.compact) {
      unawaited(
        openSoneSheetRoute<void>(
          context,
          (_) => ListenableBuilder(
            listenable: model,
            builder: (_, _) => LibraryView._group(
              model: model,
              section: section,
              value: group.key,
            ),
          ),
          underlayHeaderHeight: widget.underlayHeaderHeight?.call(),
        ),
      );
      return;
    }
    _returnTo = (section: model.section, value: model.sectionValue, mode: mode);
    model.setScope(section, group.key);
  }

  void _openPlaylist(String playlistId) {
    final model = widget.model;
    if (widget.compact) {
      unawaited(showPlaylistPage(context, model, playlistId));
      return;
    }
    _returnTo = (
      section: model.section,
      value: model.sectionValue,
      mode: CollectionMode.playlists,
    );
    model.setScope(LibrarySection.playlist, playlistId);
  }

  void _closeGroup() {
    if (widget._group != null) {
      unawaited(Navigator.of(context).maybePop());
      return;
    }
    final model = widget.model;
    final fallback = switch (model.section) {
      LibrarySection.album => CollectionMode.albums,
      LibrarySection.playlist => CollectionMode.playlists,
      _ => CollectionMode.artists,
    };
    final origin = _returnTo;
    _returnTo = null;
    model.setScope(origin?.section ?? LibrarySection.library, origin?.value);
    model.setMode(origin?.mode ?? fallback);
  }

  List<_TrackGroup> _groupsFor(List<ShellTrack> tracks, CollectionMode mode) {
    if (!identical(tracks, _groupedTracks) || mode != _groupedMode) {
      final albums = mode == CollectionMode.albums;
      final groups = <String, _TrackGroup>{};
      void addToGroup(
        String key,
        String title,
        String? artist,
        ShellTrack track,
      ) {
        final group = groups.putIfAbsent(
          key,
          () => _TrackGroup(key, title, artist),
        );
        group.count++;
        group.artwork ??= track.artwork;
        group.artworkPath ??= track.localPath;
      }

      for (final track in tracks) {
        if (albums) {
          addToGroup(
            track.albumKey,
            widget.model.albumTitle(track.albumKey) ?? track.album,
            track.albumArtist,
            track,
          );
          continue;
        }
        if (track.artists.isEmpty) {
          addToGroup('', '', null, track);
          continue;
        }
        for (final name in track.artists) {
          final key = normalizeArtistKey(name);
          addToGroup(key, widget.model.artistTitle(key) ?? name, null, track);
        }
      }
      _groupedTracks = tracks;
      _groupedMode = mode;
      _groups = groups.values.toList(growable: false);
    }
    return _groups;
  }

  @override
  Widget build(BuildContext context) {
    final scrollController = _detailScrollController;
    final content = _buildContent(context);
    return PopScope(
      canPop: !_selectionMode,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selectionMode) _cancelSelection();
      },
      child: scrollController == null
          ? content
          : SoneSwipeDismissSheet(
              scrollController: scrollController,
              overlay: !widget.model.miniPlayerVisible
                  ? null
                  : Positioned(
                      left: SoneSpace.md,
                      right: SoneSpace.md,
                      bottom: SoneSpace.sm,
                      child: MiniPlayer(
                        model: widget.model,
                        onOpen: () =>
                            openNowPlayingSheet(context, widget.model),
                      ),
                    ),
              child: content,
            ),
    );
  }

  Widget _buildContent(BuildContext context) {
    final model = widget.model;
    final compact = widget.compact;
    final selected = _selectedTracks.values.toList(growable: false);
    final inPlaylist = _section == LibrarySection.playlist;
    final hasSelection = selected.isNotEmpty && !_deletionPending;
    final allFavorite = hasSelection && selected.every(model.isFavorite);
    final hasEditable = hasSelection && selected.any(model.canEditTrack);
    final hasRemovable =
        hasSelection && !inPlaylist && selected.any(model.canRemoveLocalTrack);
    final bottomOffset = compact
        ? (model.miniPlayerVisible ? 88.0 : SoneSpace.sm)
        : SoneSpace.lg;

    return Focus(
      focusNode: _selectionFocus,
      skipTraversal: true,
      onKeyEvent: (_, event) {
        if (_selectionMode &&
            event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.escape) {
          _cancelSelection();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          _buildList(context),
          if (_selectionMode)
            Positioned(
              left: compact ? SoneSpace.md : SoneSpace.xl,
              right: compact ? SoneSpace.md : SoneSpace.xl,
              bottom: bottomOffset,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 620),
                  child: _LibrarySelectionBar(
                    count: _selectedTracks.length,
                    compact: compact,
                    deleting: _deletingFiles,
                    allFavorite: allFavorite,
                    canManagePlaylists: model.canManagePlaylists,
                    inPlaylist: inPlaylist && model.canManagePlaylists,
                    hasEditable: hasEditable,
                    hasRemovable: hasRemovable,
                    hasSelection: hasSelection,
                    onPlayNext: hasSelection
                        ? () => _enqueueSelected(playNext: true)
                        : null,
                    onAddToQueue: hasSelection
                        ? () => _enqueueSelected(playNext: false)
                        : null,
                    onToggleFavorite: hasSelection
                        ? _toggleSelectedFavorites
                        : null,
                    onAddToPlaylist: hasSelection && model.canManagePlaylists
                        ? () => unawaited(_addSelectedToPlaylist())
                        : null,
                    onEdit: hasEditable
                        ? () => unawaited(_editSelectedTracks())
                        : null,
                    onRemoveFromPlaylist:
                        hasSelection && inPlaylist && model.canManagePlaylists
                        ? _removeSelectedFromPlaylist
                        : null,
                    onRemove: hasRemovable ? _removeSelectedTracks : null,
                    onDelete: hasRemovable
                        ? () => unawaited(_deleteSelectedTracks())
                        : null,
                    onCancel: _deletingFiles ? null : _cancelSelection,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildList(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final model = widget.model;
    final compact = widget.compact;
    final section = _section;
    final sectionValue = _sectionValue;
    final title = sectionTitle(l10n, section, sectionValue, model);
    final playlistId = section == LibrarySection.playlist ? sectionValue : null;
    final drillDown =
        section == LibrarySection.album ||
        section == LibrarySection.artist ||
        playlistId != null;
    final mode = drillDown ? CollectionMode.tracks : model.mode;
    final tracks = _tracks;
    final scrollController = _detailScrollController;
    if (!drillDown) _returnTo = null;

    return LayoutBuilder(
      builder: (context, constraints) {
        // The IME shrinks the compact scroll viewport, not its header spacing.
        final short = !compact && constraints.maxHeight < 470;
        // One page inset per breakpoint. Headings, search and grid cards share
        // it; the track highlight band backs off by the row content inset so
        // artwork still lines up with the heading.
        final pageInset = compact ? SoneSpace.lg : SoneSpace.xl;
        final width = constraints.maxWidth - pageInset * 2;
        final scaler = MediaQuery.textScalerOf(context);
        final scale = scaler.scale(14);
        final artistColumn = !compact && width >= 460 && scale <= 21;
        final timeWidth = scale * 3.5;
        final timeColumn =
            !compact && width >= math.max(310.0, 230.0 + timeWidth);
        final titleHeight = scaler.scale(compact ? 15 : 14) * 1.2;
        final artistHeight = artistColumn
            ? 0.0
            : scaler.scale(compact ? 13 : 12) * 1.2 + 2;
        final rowHeight = math.max(
          compact ? 62.0 : 56.0,
          titleHeight + artistHeight + SoneSpace.lg,
        );
        final inset = EdgeInsets.symmetric(horizontal: pageInset - _rowInset);
        final gridInset = EdgeInsets.symmetric(horizontal: pageInset);
        final headerInset = pageInset;
        final showFloatingSearch =
            section == LibrarySection.library && _floatingSearch;
        final floatingBottomClearance =
            (compact ? 92.0 : SoneSpace.sm) + (_selectionMode ? 72.0 : 0.0);
        final fadeColor = compact
            ? SonePalette.background
            : SonePalette.surface;
        final ambientActive =
            compact &&
            AmbientBackdropScope.of(context) != AmbientBackdropMode.off;
        final fadeIntoArtwork =
            compact && AmbientBackdropScope.prefsOf(context).activeOnMain;
        final topFadeDuration = MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 160);
        final topFadeHeight = compact ? 64.0 : 28.0;
        // The phone keeps the same bottom wash with or without the mini player,
        // so the list end never jumps in height.
        final bottomFadeHeight = compact ? 48.0 : 34.0;
        final scrollBody = NotificationListener<ScrollNotification>(
          onNotification: (notification) {
            if (notification is ScrollUpdateNotification) {
              _updateFloatingSearch(
                notification.metrics.pixels,
                userDragged: notification.dragDetails != null,
              );
            } else if (notification is ScrollEndNotification) {
              _updateFloatingSearch(notification.metrics.pixels);
            }
            return false;
          },
          child: CustomScrollView(
            key: ValueKey((section, sectionValue)),
            controller: scrollController,
            physics: scrollController == null
                ? null
                : const ClampingScrollPhysics(
                    parent: AlwaysScrollableScrollPhysics(),
                  ),
            primary: false,
            cacheExtent: 900,
            slivers: [
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    headerInset,
                    pageInset,
                    headerInset,
                    SoneSpace.lg,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (playlistId != null)
                        PlaylistDetailHeader(
                          model: model,
                          playlistId: playlistId,
                          tracks: tracks,
                          compact: compact,
                          onBack: _closeGroup,
                        )
                      else ...[
                        if (drillDown) ...[
                          TextButton.icon(
                            autofocus: !compact,
                            onPressed: _closeGroup,
                            icon: const Icon(
                              Icons.arrow_back_rounded,
                              size: 17,
                            ),
                            label: Text(
                              scrollController != null
                                  ? l10n.back
                                  : section == LibrarySection.album
                                  ? l10n.backToAlbums
                                  : l10n.backToArtists,
                            ),
                            style: TextButton.styleFrom(
                              foregroundColor: SonePalette.muted,
                              minimumSize: Size(0, compact ? 44 : 32),
                              padding: const EdgeInsets.symmetric(
                                horizontal: SoneSpace.sm,
                              ),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                          ),
                          const SizedBox(height: SoneSpace.sm),
                        ],
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Semantics(
                                header: true,
                                child: Text(
                                  title,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: compact
                                      ? _compactHeadline
                                      : SoneType.headline,
                                ),
                              ),
                            ),
                            ?widget.titleActions,
                          ],
                        ),
                        const SizedBox(height: SoneSpace.sm),
                        Text(
                          section == LibrarySection.library
                              ? l10n.trackCountAllSources(tracks.length)
                              : l10n.trackCount(tracks.length),
                          style: SoneType.metadata,
                        ),
                        ?widget.sourceControls,
                        if (section == LibrarySection.library) ...[
                          SizedBox(height: short ? SoneSpace.md : SoneSpace.lg),
                          KeyedSubtree(
                            key: _inlineSearchKey,
                            child: ExcludeFocus(
                              excluding: showFloatingSearch,
                              child: ExcludeSemantics(
                                excluding: showFloatingSearch,
                                child: IgnorePointer(
                                  ignoring: showFloatingSearch,
                                  child: Opacity(
                                    opacity: showFloatingSearch ? 0 : 1,
                                    child: SoneSearchField(
                                      controller: _searchText,
                                      focusNode: showFloatingSearch
                                          ? null
                                          : _searchFocus,
                                      hint: l10n.searchHint,
                                      label: l10n.searchLibrary,
                                      clearLabel: l10n.clearSearch,
                                      onChanged: _onQueryChanged,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                        if (section == LibrarySection.library &&
                            mode != CollectionMode.playlists &&
                            model.pendingDuplicateGroups.isNotEmpty) ...[
                          SizedBox(height: short ? SoneSpace.sm : SoneSpace.md),
                          DuplicatesNoticeBanner(
                            count: model.pendingDuplicateGroups.length,
                            onReview: () => unawaited(
                              showDuplicatesReviewSheet(context, model),
                            ),
                          ),
                        ],
                        if (!drillDown) ...[
                          SizedBox(height: short ? SoneSpace.md : SoneSpace.lg),
                          _CollectionTabs(
                            mode: mode,
                            compact: compact,
                            showPlaylists:
                                section == LibrarySection.library &&
                                model.canManagePlaylists,
                            onChanged: model.setMode,
                          ),
                        ],
                      ],
                    ],
                  ),
                ),
              ),
              if (mode == CollectionMode.playlists)
                PlaylistCollectionSliver(
                  model: model,
                  compact: compact,
                  width: width,
                  inset: gridInset,
                  bottomPadding: compact ? 92.0 : SoneSpace.lg,
                  onOpen: _openPlaylist,
                )
              else if (tracks.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: playlistId != null && model.canManagePlaylists
                      ? Padding(
                          padding: const EdgeInsets.all(SoneSpace.xl),
                          child: Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  l10n.playlistEmpty,
                                  style: SoneType.sectionTitle,
                                ),
                                const SizedBox(height: SoneSpace.xs),
                                Text(
                                  l10n.playlistEmptyHint,
                                  textAlign: TextAlign.center,
                                  style: SoneType.metadata,
                                ),
                                const SizedBox(height: SoneSpace.lg),
                                FilledButton.icon(
                                  onPressed: () => unawaited(
                                    showPlaylistTrackPicker(
                                      context,
                                      model,
                                      playlistId,
                                    ),
                                  ),
                                  icon: const Icon(Icons.add_rounded),
                                  label: Text(l10n.addTracks),
                                ),
                              ],
                            ),
                          ),
                        )
                      : _LibraryEmpty(
                          section: section,
                          sourceConnected: model.hasSources,
                          searching:
                              section == LibrarySection.library &&
                              model.hasTracks &&
                              model.query.trim().isNotEmpty,
                        ),
                )
              else if (mode == CollectionMode.tracks) ...[
                if (!compact)
                  SliverPadding(
                    padding: inset,
                    sliver: SliverToBoxAdapter(
                      child: Container(
                        padding: const EdgeInsets.fromLTRB(
                          _rowInset,
                          SoneSpace.xs,
                          _menuWidth,
                          SoneSpace.sm,
                        ),
                        decoration: const BoxDecoration(
                          border: Border(
                            bottom: BorderSide(color: SonePalette.border),
                          ),
                        ),
                        child: DefaultTextStyle(
                          style: SoneType.eyebrow,
                          child: _TrackColumns(
                            title: Text(l10n.columnTitle),
                            artist: artistColumn
                                ? Text(l10n.columnArtist)
                                : null,
                            time: timeColumn
                                ? Tooltip(
                                    message: l10n.duration,
                                    child: const Icon(
                                      Icons.schedule_rounded,
                                      size: 15,
                                      color: SonePalette.dim,
                                    ),
                                  )
                                : null,
                            timeWidth: timeWidth,
                          ),
                        ),
                      ),
                    ),
                  ),
                SliverPadding(
                  padding: inset.copyWith(
                    top: compact ? 0 : SoneSpace.xs,
                    bottom: floatingBottomClearance,
                  ),
                  sliver: SliverFixedExtentList.builder(
                    itemExtent: rowHeight,
                    itemCount: tracks.length,
                    itemBuilder: (context, index) {
                      final track = tracks[index];
                      return LibraryTrackRow(
                        key: ValueKey(track.id),
                        model: model,
                        track: track,
                        compact: compact,
                        selected: model.selectedId == track.id,
                        current: model.current?.id == track.id,
                        artistColumn: artistColumn,
                        timeColumn: timeColumn,
                        timeWidth: timeWidth,
                        selectionMode: _selectionMode,
                        checked: _selectedTracks.containsKey(track.id),
                        onStartSelection: !_deletionPending
                            ? () => _startSelection(track)
                            : null,
                        onToggleSelection: !_deletionPending
                            ? () => _toggleSelection(track)
                            : null,
                        playlistId: playlistId,
                        onPlay: scrollController == null
                            ? null
                            : () => model.playTrack(track, groupTracks: tracks),
                      );
                    },
                  ),
                ),
              ] else
                _GroupGrid(
                  groups: _groupsFor(tracks, mode),
                  albums: mode == CollectionMode.albums,
                  width: width,
                  compact: compact,
                  inset: gridInset,
                  bottomPadding: compact ? 92.0 : SoneSpace.lg,
                  onOpen: (group) => _openGroup(mode, group),
                ),
            ],
          ),
        );
        return Stack(
          fit: StackFit.expand,
          children: [
            if (fadeIntoArtwork)
              TweenAnimationBuilder<double>(
                tween: Tween(end: _scrolledFromTop ? 1.0 : 0.0),
                duration: topFadeDuration,
                child: scrollBody,
                builder: (_, amount, child) => _ScrollTopFade(
                  height: topFadeHeight,
                  amount: amount,
                  child: child,
                ),
              )
            else ...[
              scrollBody,
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                height: topFadeHeight,
                child: IgnorePointer(
                  child: AnimatedOpacity(
                    opacity: _scrolledFromTop ? 1 : 0,
                    duration: topFadeDuration,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: compact
                              ? [
                                  fadeColor,
                                  fadeColor.withValues(alpha: 0.78),
                                  fadeColor.withValues(alpha: 0.34),
                                  fadeColor.withValues(alpha: 0),
                                ]
                              : [fadeColor, fadeColor.withValues(alpha: 0)],
                          stops: compact ? _topFadeStops : null,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
            if (!ambientActive ||
                AmbientBackdropScope.of(context) !=
                    AmbientBackdropMode.fullScreen)
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                height: bottomFadeHeight,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.bottomCenter,
                        end: Alignment.topCenter,
                        colors: [
                          fadeColor,
                          fadeColor.withValues(alpha: 0.72),
                          fadeColor.withValues(alpha: 0),
                        ],
                        stops: const [0, 0.45, 1],
                      ),
                    ),
                  ),
                ),
              ),
            if (section == LibrarySection.library)
              Positioned(
                // Clear the floating field's shadow: clipped at the viewport
                // top it read as a border under the Sone header.
                top: SoneSpace.lg,
                left: headerInset,
                right: headerInset,
                child: IgnorePointer(
                  ignoring: !showFloatingSearch,
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 520),
                      child: AnimatedSwitcher(
                        duration: const Duration(milliseconds: 200),
                        switchInCurve: Curves.easeOutCubic,
                        switchOutCurve: Curves.easeInCubic,
                        transitionBuilder: (child, animation) =>
                            SlideTransition(
                              position: Tween<Offset>(
                                begin: const Offset(0, -0.4),
                                end: Offset.zero,
                              ).animate(animation),
                              child: FadeTransition(
                                opacity: animation,
                                child: child,
                              ),
                            ),
                        child: showFloatingSearch
                            ? SoneSearchField(
                                key: const ValueKey('floating-search'),
                                controller: _searchText,
                                focusNode: _searchFocus,
                                hint: l10n.searchHint,
                                label: l10n.searchLibrary,
                                clearLabel: l10n.clearSearch,
                                floating: true,
                                onChanged: _onQueryChanged,
                              )
                            : const SizedBox.shrink(),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Fade the rows, not the artwork behind them, so the top edge continues the
/// same backdrop as the wordmark instead of adding a dark stripe.
final class _ScrollTopFade extends SingleChildRenderObjectWidget {
  const _ScrollTopFade({
    required this.height,
    required this.amount,
    super.child,
  });

  final double height;
  final double amount;

  @override
  _RenderScrollTopFade createRenderObject(BuildContext context) =>
      _RenderScrollTopFade()
        ..height = height
        ..amount = amount;

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderScrollTopFade renderObject,
  ) => renderObject
    ..height = height
    ..amount = amount;
}

final class _RenderScrollTopFade extends RenderProxyBox {
  double _height = 0;
  double _amount = 0;
  ui.Shader? _shader;

  set height(double value) {
    if (_height == value) return;
    _height = value;
    _updateShader();
  }

  set amount(double value) {
    if (_amount == value) return;
    if ((_amount == 0) != (value == 0)) markNeedsCompositingBitsUpdate();
    _amount = value;
    _updateShader();
  }

  void _updateShader() {
    _shader = _amount == 0 || _height <= 0
        ? null
        : ui.Gradient.linear(Offset.zero, Offset(0, _height), [
            Colors.white.withValues(alpha: _amount),
            Colors.white.withValues(alpha: _amount * 0.78),
            Colors.white.withValues(alpha: _amount * 0.34),
            const Color(0x00FFFFFF),
          ], _topFadeStops);
    markNeedsPaint();
  }

  @override
  bool get alwaysNeedsCompositing => _shader != null && child != null;

  @override
  void paint(PaintingContext context, Offset offset) {
    final shader = _shader;
    if (shader == null || child == null) {
      layer = null;
      super.paint(context, offset);
      return;
    }
    final mask = (layer as ShaderMaskLayer?) ?? ShaderMaskLayer();
    mask
      ..shader = shader
      ..maskRect = offset & Size(size.width, math.min(size.height, _height))
      ..blendMode = BlendMode.dstOut;
    layer = mask;
    context.pushLayer(mask, super.paint, offset);
  }
}

enum _SelectionQueueAction { playNext, addToQueue }

enum _SelectionDeleteAction {
  removeFromPlaylist,
  removeFromLibrary,
  deleteFiles,
}

class _LibrarySelectionBar extends StatelessWidget {
  const _LibrarySelectionBar({
    required this.count,
    required this.compact,
    required this.deleting,
    required this.allFavorite,
    required this.canManagePlaylists,
    required this.inPlaylist,
    required this.hasEditable,
    required this.hasRemovable,
    required this.hasSelection,
    required this.onPlayNext,
    required this.onAddToQueue,
    required this.onToggleFavorite,
    required this.onAddToPlaylist,
    required this.onEdit,
    required this.onRemoveFromPlaylist,
    required this.onRemove,
    required this.onDelete,
    required this.onCancel,
  });

  final int count;
  final bool compact;
  final bool deleting;
  final bool allFavorite;
  final bool canManagePlaylists;
  final bool inPlaylist;
  final bool hasEditable;
  final bool hasRemovable;
  final bool hasSelection;
  final VoidCallback? onPlayNext;
  final VoidCallback? onAddToQueue;
  final VoidCallback? onToggleFavorite;
  final VoidCallback? onAddToPlaylist;
  final VoidCallback? onEdit;
  final VoidCallback? onRemoveFromPlaylist;
  final VoidCallback? onRemove;
  final VoidCallback? onDelete;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final errorColor = Theme.of(context).colorScheme.error;
    final showDeleteMenu = inPlaylist || hasRemovable;
    final buttonSize = compact ? 42.0 : 40.0;

    Widget actionIcon({
      required Key key,
      required IconData icon,
      required String tooltip,
      required VoidCallback? onPressed,
      Color? color,
    }) {
      return IconButton(
        key: key,
        tooltip: tooltip,
        onPressed: onPressed,
        color: color ?? SonePalette.foreground,
        disabledColor: SonePalette.dim,
        constraints: BoxConstraints.tightFor(
          width: buttonSize,
          height: buttonSize,
        ),
        padding: EdgeInsets.zero,
        icon: Icon(icon, size: 20),
      );
    }

    PopupMenuItem<T> menuItem<T>({
      Key? key,
      required T value,
      required IconData icon,
      required String label,
      Color? color,
    }) {
      return PopupMenuItem<T>(
        key: key,
        value: value,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 18, color: color ?? SonePalette.muted),
            const SizedBox(width: SoneSpace.md),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: color == null ? null : TextStyle(color: color),
              ),
            ),
          ],
        ),
      );
    }

    return Material(
      key: const ValueKey('local-library-selection'),
      color: SonePalette.elevated,
      elevation: 0,
      shadowColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(SoneRadius.panel),
        side: const BorderSide(color: SonePalette.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: FocusTraversalGroup(
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: SoneSpace.xs,
            vertical: SoneSpace.xs,
          ),
          child: Row(
            children: [
              IconButton(
                key: const ValueKey('cancel-local-selection'),
                tooltip: l10n.cancelSelection,
                onPressed: onCancel,
                constraints: BoxConstraints.tightFor(
                  width: buttonSize,
                  height: buttonSize,
                ),
                padding: EdgeInsets.zero,
                icon: const Icon(Icons.close_rounded, size: 20),
              ),
              Expanded(
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    deleting
                        ? l10n.deletingLocalFiles
                        : compact
                        ? '$count'
                        : l10n.localTracksSelected(count),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: SoneType.title.copyWith(
                      fontFeatures: tabularFigures,
                    ),
                  ),
                ),
              ),
              SizedBox.square(
                dimension: buttonSize,
                child: PopupMenuButton<_SelectionQueueAction>(
                  key: const ValueKey('selection-queue-menu'),
                  enabled: hasSelection,
                  tooltip: l10n.addToQueue,
                  padding: EdgeInsets.zero,
                  icon: Icon(
                    Icons.queue_music_rounded,
                    size: 20,
                    color: hasSelection
                        ? SonePalette.foreground
                        : SonePalette.dim,
                  ),
                  onSelected: (action) {
                    switch (action) {
                      case _SelectionQueueAction.playNext:
                        onPlayNext?.call();
                      case _SelectionQueueAction.addToQueue:
                        onAddToQueue?.call();
                    }
                  },
                  itemBuilder: (_) => [
                    menuItem(
                      value: _SelectionQueueAction.playNext,
                      icon: Icons.playlist_play_rounded,
                      label: l10n.playNext,
                    ),
                    menuItem(
                      value: _SelectionQueueAction.addToQueue,
                      icon: Icons.queue_music_rounded,
                      label: l10n.addToQueue,
                    ),
                  ],
                ),
              ),
              actionIcon(
                key: const ValueKey('selection-favorite'),
                icon: allFavorite
                    ? Icons.favorite_rounded
                    : Icons.favorite_border_rounded,
                tooltip: allFavorite ? l10n.removeFavorite : l10n.addFavorite,
                color: allFavorite
                    ? SonePalette.of(context).accent
                    : SonePalette.foreground,
                onPressed: onToggleFavorite,
              ),
              if (canManagePlaylists)
                actionIcon(
                  key: const ValueKey('selection-playlist'),
                  icon: Icons.playlist_add_rounded,
                  tooltip: l10n.addToPlaylist,
                  onPressed: onAddToPlaylist,
                ),
              actionIcon(
                key: const ValueKey('selection-edit'),
                icon: Icons.edit_outlined,
                tooltip: l10n.editTrack,
                onPressed: onEdit,
              ),
              if (showDeleteMenu)
                SizedBox.square(
                  dimension: buttonSize,
                  child: PopupMenuButton<_SelectionDeleteAction>(
                    key: const ValueKey('selection-delete-menu'),
                    enabled: hasSelection && !deleting,
                    tooltip: l10n.selectionDeleteActions,
                    padding: EdgeInsets.zero,
                    icon: deleting
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(
                            Icons.delete_outline_rounded,
                            size: 20,
                            color: hasSelection ? errorColor : SonePalette.dim,
                          ),
                    onSelected: (action) {
                      switch (action) {
                        case _SelectionDeleteAction.removeFromPlaylist:
                          onRemoveFromPlaylist?.call();
                        case _SelectionDeleteAction.removeFromLibrary:
                          onRemove?.call();
                        case _SelectionDeleteAction.deleteFiles:
                          onDelete?.call();
                      }
                    },
                    itemBuilder: (_) => [
                      if (inPlaylist && onRemoveFromPlaylist != null)
                        menuItem(
                          key: const ValueKey('remove-from-playlist-tracks'),
                          value: _SelectionDeleteAction.removeFromPlaylist,
                          icon: Icons.playlist_remove_rounded,
                          label: l10n.removeFromPlaylist,
                        ),
                      if (hasRemovable && onRemove != null)
                        menuItem(
                          key: const ValueKey('remove-local-tracks'),
                          value: _SelectionDeleteAction.removeFromLibrary,
                          icon: Icons.remove_circle_outline_rounded,
                          label: l10n.removeFromLibrary,
                        ),
                      if (hasRemovable && onDelete != null)
                        menuItem(
                          key: const ValueKey('delete-local-files'),
                          value: _SelectionDeleteAction.deleteFiles,
                          icon: Icons.delete_outline_rounded,
                          label: l10n.deleteFromDevice,
                          color: errorColor,
                        ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

String _artistName(AppLocalizations l10n, String artist) =>
    artist.isEmpty ? l10n.unknownArtist : artist;

class _CollectionTabs extends StatelessWidget {
  const _CollectionTabs({
    required this.mode,
    required this.compact,
    required this.showPlaylists,
    required this.onChanged,
  });

  final CollectionMode mode;
  final bool compact;
  final bool showPlaylists;
  final ValueChanged<CollectionMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final palette = SonePalette.of(context);
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    final duration = disableAnimations
        ? Duration.zero
        : const Duration(milliseconds: 180);
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        spacing: compact ? SoneSpace.xs : SoneSpace.sm,
        children: [
          for (final option in CollectionMode.values)
            if (option != CollectionMode.playlists || showPlaylists)
              Builder(
                builder: (context) {
                  final selected = mode == option;
                  final label = switch (option) {
                    CollectionMode.tracks => l10n.tracks,
                    CollectionMode.albums => l10n.albums,
                    CollectionMode.artists => l10n.artists,
                    CollectionMode.playlists => l10n.playlistsTab,
                  };
                  return InkWell(
                    borderRadius: BorderRadius.circular(SoneRadius.control),
                    onTap: () => onChanged(option),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: SoneSpace.sm,
                        vertical: SoneSpace.xs + 2,
                      ),
                      child: IntrinsicWidth(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              label,
                              style: Theme.of(context).textTheme.titleSmall
                                  ?.copyWith(
                                    color: selected
                                        ? SonePalette.foreground
                                        : SonePalette.muted,
                                    fontWeight: selected
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    fontSize: compact ? 14 : 15,
                                  ),
                            ),
                            const SizedBox(height: 5),
                            AnimatedContainer(
                              duration: duration,
                              height: 2,
                              decoration: BoxDecoration(
                                color: selected
                                    ? palette.accent
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(
                                  SoneRadius.pill,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
        ],
      ),
    );
  }
}

class _LibraryEmpty extends StatelessWidget {
  const _LibraryEmpty({
    required this.section,
    required this.searching,
    required this.sourceConnected,
  });

  final LibrarySection section;
  final bool searching, sourceConnected;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final emptySection =
        section == LibrarySection.library && sourceConnected && !searching
        ? LibrarySection.source
        : section;
    final (icon, title, message) = switch (emptySection) {
      LibrarySection.library when searching => (
        Icons.search_off_rounded,
        l10n.noResults,
        l10n.noResultsHint,
      ),
      LibrarySection.favorites => (
        Icons.favorite_border_rounded,
        l10n.favoritesEmpty,
        l10n.favoritesEmptyHint,
      ),
      LibrarySection.playlist => (
        Icons.playlist_play_rounded,
        l10n.playlistEmpty,
        l10n.playlistEmptyHint,
      ),
      LibrarySection.source => (
        Icons.library_music_outlined,
        l10n.sourceEmpty,
        l10n.sourceEmptyHint,
      ),
      LibrarySection.album || LibrarySection.artist => (
        Icons.music_note_outlined,
        l10n.collectionEmpty,
        l10n.collectionEmptyHint,
      ),
      LibrarySection.library ||
      LibrarySection.search ||
      LibrarySection.settings => (
        Icons.library_music_outlined,
        l10n.libraryEmpty,
        l10n.libraryEmptyHint,
      ),
    };
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 344),
        child: Padding(
          padding: const EdgeInsets.all(SoneSpace.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SoneSurface(
                color: SonePalette.elevated,
                child: Padding(
                  padding: const EdgeInsets.all(SoneSpace.lg),
                  child: Icon(icon, color: SonePalette.muted, size: 24),
                ),
              ),
              const SizedBox(height: SoneSpace.lg),
              Text(
                title,
                textAlign: TextAlign.center,
                style: SoneType.sectionTitle,
              ),
              const SizedBox(height: SoneSpace.xs),
              Text(
                message,
                textAlign: TextAlign.center,
                style: SoneType.metadata,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

const double _rowInset = 8;
const double _menuWidth = 36;
const double _compactMenuWidth = 48;

class _TrackColumns extends StatelessWidget {
  const _TrackColumns({
    required this.title,
    required this.artist,
    required this.time,
    required this.timeWidth,
  });

  final Widget title;
  final Widget? artist;
  final Widget? time;
  final double timeWidth;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(flex: 3, child: title),
        if (artist case final artist?) ...[
          const SizedBox(width: SoneSpace.md),
          Expanded(flex: 2, child: artist),
        ],
        if (time case final time?) ...[
          const SizedBox(width: SoneSpace.sm),
          SizedBox(
            width: timeWidth,
            child: Align(
              alignment: AlignmentDirectional.centerEnd,
              child: time,
            ),
          ),
        ],
      ],
    );
  }
}

/// Dense track list row used in both the main library and opened playlists.
class LibraryTrackRow extends StatefulWidget {
  const LibraryTrackRow({
    required this.model,
    required this.track,
    required this.compact,
    required this.selected,
    required this.current,
    required this.artistColumn,
    required this.timeColumn,
    required this.timeWidth,
    this.playlistId,
    this.onPlay,
    this.selectionMode = false,
    this.checked = false,
    this.onStartSelection,
    this.onToggleSelection,
    super.key,
  });

  final ShellController model;
  final ShellTrack track;
  final bool compact, selected, current, artistColumn, timeColumn;
  final double timeWidth;
  final String? playlistId;
  final VoidCallback? onPlay;
  final bool selectionMode, checked;
  final VoidCallback? onStartSelection, onToggleSelection;

  @override
  State<LibraryTrackRow> createState() => _LibraryTrackRowState();
}

enum _TrackAction {
  next,
  enqueue,
  favorite,
  playlist,
  removePlaylist,
  edit,
  share,
}

class _LibraryTrackRowState extends State<LibraryTrackRow> {
  static final _artistStyle = SoneType.caption.copyWith(height: 1.2);
  static final _compactArtistStyle = SoneType.metadata.copyWith(height: 1.2);
  static final _timeStyle = SoneType.time.copyWith(fontSize: 12);

  bool _hover = false;
  bool _focus = false;
  bool _pressed = false;
  double _pressTravel = 0;
  DateTime? _lastTapAt;
  final _rowFocus = FocusNode(debugLabel: 'Library track');

  static const _pressDuration = Duration(milliseconds: 90);

  bool get _rowEnabled =>
      !widget.selectionMode || widget.onToggleSelection != null;

  @override
  void didUpdateWidget(covariant LibraryTrackRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectionMode != widget.selectionMode) {
      _lastTapAt = null;
      _pressed = false;
      _pressTravel = 0;
    }
  }

  // InkWell reports a press only after the 100 ms tap deadline while a
  // scrollable competes in the gesture arena, so row feedback tracks the raw
  // pointer and paints one immediate tint instead. The InkWell keeps gestures
  // and focus; its delayed splash and highlight colors are disabled.
  void _handlePressDown(PointerDownEvent _) {
    if (!_rowEnabled) return;
    _pressTravel = 0;
    _setPressed(true);
  }

  void _handlePressMove(PointerMoveEvent event) {
    if (!_pressed) return;
    _pressTravel += event.delta.distance;
    if (_pressTravel > kTouchSlop) _setPressed(false);
  }

  void _setPressed(bool value) {
    if (!mounted || _pressed == value) return;
    setState(() => _pressed = value);
  }

  @override
  void dispose() {
    _rowFocus.dispose();
    super.dispose();
  }

  void _startSelection() {
    _lastTapAt = null;
    widget.onStartSelection?.call();
    _rowFocus.requestFocus();
  }

  void _play() => widget.onPlay != null
      ? widget.onPlay!()
      : widget.model.playTrack(widget.track);

  void _playOrToggle() {
    if (widget.selectionMode) {
      widget.onToggleSelection?.call();
      return;
    }
    if (widget.current) {
      widget.model.togglePlayback();
    } else {
      _play();
    }
  }

  void _handleTap() {
    if (widget.selectionMode) {
      _lastTapAt = null;
      widget.onToggleSelection?.call();
      return;
    }
    if (widget.compact) {
      _playOrToggle();
      return;
    }
    widget.model.select(widget.track);
    final now = DateTime.now();
    final previous = _lastTapAt;
    if (previous != null &&
        now.difference(previous) <= const Duration(milliseconds: 350)) {
      _lastTapAt = null;
      _playOrToggle();
    } else {
      _lastTapAt = now;
    }
  }

  Future<void> _showActions(
    BuildContext anchor, {
    Offset? globalPosition,
  }) async {
    if (widget.selectionMode) return;
    final l10n = AppLocalizations.of(context);
    final model = widget.model;
    final track = widget.track;
    final navigator = Navigator.of(context, rootNavigator: true);
    final overlay = navigator.overlay!.context.findRenderObject()! as RenderBox;
    final box = anchor.findRenderObject()! as RenderBox;
    final point = overlay.globalToLocal(
      globalPosition ??
          box.localToGlobal(Offset(box.size.width, box.size.height)),
    );
    final position = RelativeRect.fromSize(point & Size.zero, overlay.size);
    final favorite = model.isFavorite(track);
    final itemHeight = widget.compact ? 48.0 : 40.0;
    PopupMenuItem<_TrackAction> item(
      _TrackAction action,
      IconData icon,
      String label,
    ) {
      return PopupMenuItem(
        value: action,
        height: itemHeight,
        child: Row(
          children: [
            Icon(icon, size: 18, color: SonePalette.muted),
            const SizedBox(width: SoneSpace.md),
            Flexible(child: Text(label)),
          ],
        ),
      );
    }

    final action = await showMenu<_TrackAction>(
      context: context,
      useRootNavigator: true,
      requestFocus: true,
      semanticLabel: l10n.trackActions,
      position: position,
      items: [
        item(_TrackAction.next, Icons.playlist_play_rounded, l10n.playNext),
        item(_TrackAction.enqueue, Icons.queue_music_rounded, l10n.addToQueue),
        const PopupMenuDivider(height: SoneSpace.sm),
        item(
          _TrackAction.favorite,
          favorite ? Icons.favorite_rounded : Icons.favorite_border_rounded,
          favorite ? l10n.removeFavorite : l10n.addFavorite,
        ),
        if (model.canManagePlaylists)
          item(
            _TrackAction.playlist,
            Icons.playlist_add_rounded,
            l10n.addToPlaylist,
          ),
        if (widget.playlistId != null && model.canManagePlaylists)
          item(
            _TrackAction.removePlaylist,
            Icons.remove_circle_outline_rounded,
            l10n.removeFromPlaylist,
          ),
        if (model.canEditTrack(track))
          item(_TrackAction.edit, Icons.edit_outlined, l10n.editTrack),
        if (model.canShareTrack(track) ||
            (model.lanSync != null && track.localPath != null && !model.demo))
          item(_TrackAction.share, Icons.share_outlined, l10n.shareTrack),
      ],
    );
    if (!mounted || action == null || widget.selectionMode) return;
    switch (action) {
      case _TrackAction.next:
        model.addToQueue(track, playNext: true);
      case _TrackAction.enqueue:
        model.addToQueue(track);
      case _TrackAction.favorite:
        model.toggleFavorite(track);
      case _TrackAction.edit:
        await showTrackEditor(context, model, track);
      case _TrackAction.playlist:
        await showAddTrackToPlaylistSheet(context, model, track);
      case _TrackAction.removePlaylist:
        final playlistId = widget.playlistId;
        if (playlistId != null) {
          model.removeFromPlaylist(playlistId, track);
        }
      case _TrackAction.share:
        final sync = model.lanSync;
        final path = track.localPath;
        final canLanSend = sync != null && path != null && !model.demo;
        final canSystemShare = model.canShareTrack(track);
        var doSystemShare = !canLanSend && canSystemShare;
        if (canLanSend && canSystemShare) {
          final choice = await showModalBottomSheet<String>(
            context: context,
            backgroundColor: SonePalette.surface,
            showDragHandle: true,
            builder: (ctx) => SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ListTile(
                    leading: const Icon(Icons.devices_rounded),
                    title: Text(l10n.dropSendToDevice),
                    onTap: () => Navigator.of(ctx).pop('lan'),
                  ),
                  ListTile(
                    leading: const Icon(Icons.share_outlined),
                    title: Text(l10n.shareTrack),
                    onTap: () => Navigator.of(ctx).pop('system'),
                  ),
                ],
              ),
            ),
          );
          if (!mounted || choice == null) return;
          if (choice == 'lan') {
            await showSendTrackToDeviceDialog(
              context,
              controller: sync,
              filePath: path,
              title: track.title,
              artist: track.artist,
            );
            return;
          }
          doSystemShare = true;
        } else if (canLanSend) {
          await showSendTrackToDeviceDialog(
            context,
            controller: sync,
            filePath: path,
            title: track.title,
            artist: track.artist,
          );
          return;
        }
        if (!doSystemShare) return;
        final outcome = await model.shareTrack(track);
        if (!mounted) return;
        final message = !outcome.ok
            ? l10n.shareFailed
            : outcome.copiedText != null
            ? l10n.shareCopied(outcome.copiedText!)
            : null;
        if (message != null) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(message)));
        }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final track = widget.track;
    final compact = widget.compact;
    final cover = compact ? 44.0 : 40.0;
    final menuWidth = compact ? _compactMenuWidth : _menuWidth;
    final canSelect = widget.onToggleSelection != null;
    final selected = widget.selectionMode ? widget.checked : widget.selected;
    final selectionLabel = widget.selectionMode && canSelect
        ? (widget.checked
              ? l10n.deselectLocalTrack(track.title)
              : l10n.selectLocalTrack(track.title))
        : null;
    const shape = BorderRadius.all(Radius.circular(SoneRadius.control));
    final palette = SonePalette.of(context);
    final foreground = widget.current ? palette.accent : SonePalette.foreground;
    final title = Text(
      track.title.isEmpty ? l10n.untitledTrack : track.title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: (widget.current || selected ? SoneType.title : SoneType.body)
          .copyWith(
            color: foreground,
            fontSize: compact ? 15 : 14,
            height: 1.2,
          ),
    );
    final artist = Text(
      _artistName(l10n, track.artist),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: compact ? _compactArtistStyle : _artistStyle,
    );

    final rowContent = Padding(
      padding: EdgeInsetsDirectional.only(start: _rowInset, end: menuWidth),
      child: _TrackColumns(
        title: Row(
          children: [
            TrackArtwork(
              artwork: track.artwork,
              localPath: track.localPath,
              title: track.title,
              artist: track.artist,
              album: track.album,
              size: cover,
            ),
            SizedBox(width: compact ? SoneSpace.md : SoneSpace.sm),
            Expanded(
              child: widget.artistColumn
                  ? title
                  : Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [title, const SizedBox(height: 2), artist],
                    ),
            ),
          ],
        ),
        artist: widget.artistColumn ? artist : null,
        time: widget.timeColumn
            ? Text(
                track.duration > Duration.zero
                    ? formatDuration(track.duration)
                    : '—',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _timeStyle,
              )
            : null,
        timeWidth: widget.timeWidth,
      ),
    );

    final inkRow = Semantics(
      button: !widget.selectionMode,
      selected: selected,
      checked: widget.selectionMode && canSelect ? widget.checked : null,
      enabled: widget.selectionMode ? canSelect : null,
      label: selectionLabel,
      hint: !widget.selectionMode && widget.onStartSelection != null
          ? l10n.selectLocalTrackHint
          : null,
      value: widget.current
          ? (widget.model.isPlaying
                ? l10n.currentlyPlaying
                : widget.model.isLoading
                ? l10n.loadingAudio
                : l10n.currentTrack)
          : null,
      child: CallbackShortcuts(
        bindings: {
          if (widget.selectionMode)
            const SingleActivator(
              LogicalKeyboardKey.space,
              includeRepeats: false,
            ): _handleTap,
          const SingleActivator(
            LogicalKeyboardKey.enter,
            includeRepeats: false,
          ): _playOrToggle,
          const SingleActivator(
            LogicalKeyboardKey.numpadEnter,
            includeRepeats: false,
          ): _playOrToggle,
          const SingleActivator(LogicalKeyboardKey.contextMenu): () =>
              _showActions(context),
          const SingleActivator(LogicalKeyboardKey.f10, shift: true): () =>
              _showActions(context),
        },
        child: Listener(
          onPointerDown: _handlePressDown,
          onPointerMove: _handlePressMove,
          onPointerUp: (_) => _setPressed(false),
          onPointerCancel: (_) => _setPressed(false),
          child: InkWell(
            focusNode: _rowFocus,
            onTap: widget.selectionMode && !canSelect ? null : _handleTap,
            onLongPress:
                !widget.selectionMode && widget.onStartSelection != null
                ? _startSelection
                : null,
            focusColor: palette.hoverRowFocus,
            hoverColor: Colors.transparent,
            highlightColor: Colors.transparent,
            splashFactory: NoSplash.splashFactory,
            child: rowContent,
          ),
        ),
      ),
    );

    final surface = Material(
      color: selected
          ? palette.selected
          : (!compact && _hover ? SonePalette.hover : Colors.transparent),
      borderRadius: shape,
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          IgnorePointer(
            child: AnimatedContainer(
              key: const ValueKey('library-row-press'),
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : _pressDuration,
              curve: Curves.easeOut,
              color: _pressed ? SonePalette.pressedRow : Colors.transparent,
            ),
          ),
          inkRow,
          if (widget.current)
            PositionedDirectional(
              start: 0,
              top: SoneSpace.md,
              bottom: SoneSpace.md,
              width: 2,
              child: IgnorePointer(child: ColoredBox(color: palette.accent)),
            ),
          if (!widget.selectionMode && !compact && (_hover || _focus))
            PositionedDirectional(
              start: _rowInset,
              top: 0,
              bottom: 0,
              width: cover,
              child: Center(
                child: ExcludeFocus(
                  child: SizedBox.square(
                    dimension: cover,
                    child: IconButton(
                      tooltip: widget.current && widget.model.isPlaying
                          ? l10n.pause
                          : l10n.play,
                      onPressed: _playOrToggle,
                      style: IconButton.styleFrom(
                        backgroundColor: SonePalette.artworkOverlay,
                        foregroundColor: widget.current
                            ? palette.accent
                            : SonePalette.foreground,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: EdgeInsets.zero,
                        shape: const RoundedRectangleBorder(
                          borderRadius: BorderRadius.all(
                            Radius.circular(SoneRadius.artwork),
                          ),
                        ),
                      ),
                      icon: Icon(
                        widget.current && widget.model.isPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        size: 24,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          if (widget.selectionMode && canSelect)
            PositionedDirectional(
              end: 0,
              top: 0,
              bottom: 0,
              width: menuWidth,
              child: IgnorePointer(
                child: ExcludeSemantics(
                  child: Icon(
                    widget.checked
                        ? Icons.check_box_rounded
                        : Icons.check_box_outline_blank_rounded,
                    size: 22,
                    color: widget.checked ? palette.accent : SonePalette.muted,
                  ),
                ),
              ),
            )
          else if (!widget.selectionMode)
            PositionedDirectional(
              end: 0,
              top: 0,
              bottom: 0,
              width: menuWidth,
              child: Center(
                child: Builder(
                  builder: (anchor) => SizedBox.square(
                    dimension: menuWidth,
                    child: IconButton(
                      tooltip: l10n.trackActions,
                      onPressed: () => _showActions(anchor),
                      color: compact || _hover || _focus
                          ? SonePalette.muted
                          : SonePalette.dim,
                      padding: EdgeInsets.zero,
                      icon: Icon(
                        compact
                            ? Icons.more_vert_rounded
                            : Icons.more_horiz_rounded,
                        size: 19,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );

    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: compact
          ? surface
          : Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onFocusChange: (focus) => setState(() => _focus = focus),
              child: MouseRegion(
                onEnter: (_) => setState(() => _hover = true),
                onExit: (_) => setState(() => _hover = false),
                child: GestureDetector(
                  onSecondaryTapUp: (details) => _showActions(
                    context,
                    globalPosition: details.globalPosition,
                  ),
                  child: surface,
                ),
              ),
            ),
    );
  }
}

class _TrackGroup {
  _TrackGroup(this.key, this.title, this.artist);

  final String key, title;
  final String? artist;
  int count = 0;
  int? artwork;
  String? artworkPath;
}

class _GroupGrid extends StatelessWidget {
  const _GroupGrid({
    required this.groups,
    required this.albums,
    required this.width,
    required this.compact,
    required this.inset,
    required this.bottomPadding,
    required this.onOpen,
  });

  final List<_TrackGroup> groups;
  final bool albums, compact;
  final double width, bottomPadding;
  final EdgeInsets inset;
  final ValueChanged<_TrackGroup> onOpen;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    const gap = SoneSpace.md;
    const padding = SoneSpace.sm;
    final columns = ((width + gap) / ((compact ? 128 : 148) + gap))
        .floor()
        .clamp(1, compact ? 3 : 5)
        .toInt();
    final tileWidth = (width - gap * (columns - 1)) / columns;
    final artworkSize = (tileWidth - padding * 2)
        .clamp(0.0, albums ? 180.0 : 140.0)
        .toDouble();
    final labelHeight = MediaQuery.textScalerOf(context).scale(15) * 2.5;
    return SliverPadding(
      padding: inset.copyWith(bottom: bottomPadding),
      sliver: SliverGrid.builder(
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          crossAxisSpacing: gap,
          mainAxisSpacing: gap,
          mainAxisExtent:
              artworkSize + labelHeight + padding * 2 + SoneSpace.md,
        ),
        itemCount: groups.length,
        itemBuilder: (context, index) {
          final group = groups[index];
          final artist = group.artist;
          return SoneTapCard(
            key: ValueKey(
              albums
                  ? '${group.artist ?? ''}\u0000${group.title}'
                  : group.title,
            ),
            color: SonePalette.elevated,
            pressedScale: 0.97,
            onTap: () => onOpen(group),
            child: Padding(
              padding: const EdgeInsets.all(padding),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: TrackArtwork(
                      artwork: group.artwork,
                      localPath: group.artworkPath,
                      album: albums ? group.title : '',
                      artist: albums ? (group.artist ?? '') : group.title,
                      size: artworkSize,
                      radius: albums ? SoneRadius.artwork : artworkSize / 2,
                    ),
                  ),
                  const SizedBox(height: SoneSpace.sm),
                  Text(
                    group.title.isNotEmpty
                        ? group.title
                        : albums
                        ? l10n.noAlbum
                        : l10n.unknownArtist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: SoneType.title,
                  ),
                  Text(
                    artist == null
                        ? l10n.trackCount(group.count)
                        : l10n.artistTrackCount(
                            _artistName(l10n, artist),
                            group.count,
                          ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: SoneType.caption,
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
