import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import 'artwork.dart';
import 'components.dart';
import 'design.dart';
import 'library_view.dart';
import 'model.dart';
import 'player_view.dart';
import 'shell_labels.dart';

/// 2x2 Spotify-style collage cover built from up to 4 tracks in a playlist.
final class PlaylistArtwork extends StatelessWidget {
  const PlaylistArtwork({
    required this.tracks,
    required this.size,
    this.radius = SoneRadius.control,
    super.key,
  });

  final List<ShellTrack> tracks;
  final double size;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final borderRadius = BorderRadius.circular(radius);
    if (tracks.isEmpty) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: SonePalette.elevated,
          borderRadius: borderRadius,
          border: Border.all(color: SonePalette.border),
        ),
        child: Icon(
          Icons.queue_music_rounded,
          size: size * 0.42,
          color: SonePalette.muted,
        ),
      );
    }

    if (tracks.length < 4) {
      final first = tracks.first;
      return TrackArtwork(
        artwork: first.artwork,
        localPath: first.localPath,
        title: first.title,
        artist: first.artist,
        album: first.album,
        size: size,
        radius: radius,
        priority: true,
      );
    }

    final tileSize = size / 2;
    Widget tile(ShellTrack track) => SizedBox.square(
      dimension: tileSize,
      child: TrackArtwork(
        artwork: track.artwork,
        localPath: track.localPath,
        title: track.title,
        artist: track.artist,
        album: track.album,
        size: tileSize,
        radius: 0,
      ),
    );

    return ClipRRect(
      borderRadius: borderRadius,
      child: SizedBox.square(
        dimension: size,
        child: Column(
          children: [
            Row(children: [tile(tracks[0]), tile(tracks[1])]),
            Row(children: [tile(tracks[2]), tile(tracks[3])]),
          ],
        ),
      ),
    );
  }
}

/// Collection view for browsing and creating user playlists.
final class PlaylistCollectionSliver extends StatelessWidget {
  const PlaylistCollectionSliver({
    required this.model,
    required this.compact,
    required this.width,
    required this.inset,
    required this.bottomPadding,
    required this.onOpen,
    super.key,
  });

  final ShellController model;
  final bool compact;
  final double width;
  final EdgeInsets inset;
  final double bottomPadding;
  final ValueChanged<String> onOpen;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final playlists = model.playlists;
    final columns = math.max(2, (width / 196).floor());
    final tileWidth = (width - SoneSpace.md * (columns - 1)) / columns;

    return SliverPadding(
      padding: inset.copyWith(bottom: bottomPadding),
      sliver: SliverList.list(
        children: [
          _CreatePlaylistRow(
            compact: compact,
            onTap: () => unawaited(showCreatePlaylistDialog(context, model)),
          ),
          const SizedBox(height: SoneSpace.md),
          if (playlists.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: SoneSpace.xl),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.queue_music_rounded,
                    size: 36,
                    color: SonePalette.dim,
                  ),
                  const SizedBox(height: SoneSpace.md),
                  Text(l10n.playlistsEmpty, style: SoneType.sectionTitle),
                  const SizedBox(height: SoneSpace.xs),
                  Text(
                    l10n.playlistsEmptyHint,
                    textAlign: TextAlign.center,
                    style: SoneType.metadata,
                  ),
                ],
              ),
            )
          else if (compact)
            Column(
              spacing: SoneSpace.xs,
              children: [
                for (final id in playlists)
                  _PlaylistListTile(
                    model: model,
                    playlistId: id,
                    onTap: () => onOpen(id),
                  ),
              ],
            )
          else
            Wrap(
              spacing: SoneSpace.md,
              runSpacing: SoneSpace.lg,
              children: [
                for (final id in playlists)
                  SizedBox(
                    width: tileWidth,
                    child: _PlaylistGridCard(
                      model: model,
                      playlistId: id,
                      onTap: () => onOpen(id),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

final class _CreatePlaylistRow extends StatelessWidget {
  const _CreatePlaylistRow({required this.compact, required this.onTap});

  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final boxSize = compact ? 52.0 : 44.0;
    return SoneTapCard(
      onTap: onTap,
      color: Colors.transparent,
      radius: SoneRadius.control,
      pressedScale: 0.985,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: SoneSpace.sm,
          vertical: SoneSpace.xs,
        ),
        child: Row(
          spacing: SoneSpace.md,
          children: [
            Container(
              width: boxSize,
              height: boxSize,
              decoration: BoxDecoration(
                color: SonePalette.elevated,
                borderRadius: BorderRadius.circular(SoneRadius.control),
                border: Border.all(color: SonePalette.border),
              ),
              child: Icon(
                Icons.add_rounded,
                color: SonePalette.of(context).accent,
              ),
            ),
            Expanded(
              child: Text(
                l10n.createPlaylist,
                style: SoneType.title.copyWith(fontSize: compact ? 15 : 14),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

final class _PlaylistListTile extends StatelessWidget {
  const _PlaylistListTile({
    required this.model,
    required this.playlistId,
    required this.onTap,
  });

  final ShellController model;
  final String playlistId;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final tracks = model.playlistTracks(playlistId);
    final name = playlistName(l10n, playlistId, model);
    return SoneTapCard(
      onTap: onTap,
      color: Colors.transparent,
      radius: SoneRadius.control,
      pressedScale: 0.985,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: SoneSpace.sm,
          vertical: SoneSpace.xs,
        ),
        child: Row(
          spacing: SoneSpace.md,
          children: [
            PlaylistArtwork(tracks: tracks, size: 52),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 2,
                children: [
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: SoneType.title.copyWith(fontSize: 15),
                  ),
                  Text(
                    l10n.playlistSubtitle(tracks.length),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: SoneType.metadata,
                  ),
                ],
              ),
            ),
            const Icon(Icons.chevron_right_rounded, color: SonePalette.muted),
          ],
        ),
      ),
    );
  }
}

final class _PlaylistGridCard extends StatelessWidget {
  const _PlaylistGridCard({
    required this.model,
    required this.playlistId,
    required this.onTap,
  });

  final ShellController model;
  final String playlistId;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final tracks = model.playlistTracks(playlistId);
    final name = playlistName(l10n, playlistId, model);
    return SoneTapCard(
      onTap: onTap,
      color: SonePalette.elevated,
      radius: SoneRadius.control,
      pressedScale: 0.975,
      child: Padding(
        padding: const EdgeInsets.all(SoneSpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            LayoutBuilder(
              builder: (context, constraints) => PlaylistArtwork(
                tracks: tracks,
                size: math.max(80, constraints.maxWidth),
              ),
            ),
            const SizedBox(height: SoneSpace.md),
            Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: SoneType.title,
            ),
            const SizedBox(height: SoneSpace.xs / 2),
            Text(
              l10n.playlistSubtitle(tracks.length),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: SoneType.caption,
            ),
          ],
        ),
      ),
    );
  }
}

enum _PlaylistMenuAction { rename, delete }

/// Spotify-style header shown at the top of an opened playlist view.
final class PlaylistDetailHeader extends StatelessWidget {
  const PlaylistDetailHeader({
    required this.model,
    required this.playlistId,
    required this.tracks,
    required this.compact,
    this.onBack,
    super.key,
  });

  final ShellController model;
  final String playlistId;
  final List<ShellTrack> tracks;
  final bool compact;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final name = playlistName(l10n, playlistId, model);
    final totalDuration = tracks.fold<Duration>(
      Duration.zero,
      (sum, item) => sum + item.duration,
    );
    final meta = totalDuration > Duration.zero
        ? '${l10n.playlistSubtitle(tracks.length)} · ${formatDuration(totalDuration)}'
        : l10n.playlistSubtitle(tracks.length);

    final activeHere = model.isPlaylistActive(playlistId);
    final playingHere =
        activeHere &&
        (model.isPlaying || (model.isLoading && !model.hasPlaybackError));

    final playButton = SoneIconButton(
      icon: playingHere ? Icons.pause_rounded : Icons.play_arrow_rounded,
      tooltip: playingHere ? l10n.pause : l10n.play,
      onPressed: tracks.isEmpty
          ? null
          : () => model.togglePlaylistPlayback(playlistId),
      filled: true,
      backgroundColor: tracks.isEmpty
          ? SonePalette.elevated
          : SonePalette.of(context).accent,
      size: compact ? 50 : 44,
      iconSize: compact ? 28 : 24,
    );

    final actionBar = Row(
      children: [
        if (model.canManagePlaylists) ...[
          SoneIconButton(
            icon: Icons.add_circle_outline_rounded,
            tooltip: l10n.addTracks,
            onPressed: () =>
                unawaited(showPlaylistTrackPicker(context, model, playlistId)),
            size: 42,
            iconSize: 22,
          ),
          if (!model.demo)
            PopupMenuButton<_PlaylistMenuAction>(
              tooltip: l10n.trackActions,
              icon: const Icon(
                Icons.more_horiz_rounded,
                color: SonePalette.muted,
              ),
              onSelected: (action) {
                switch (action) {
                  case _PlaylistMenuAction.rename:
                    unawaited(
                      showRenamePlaylistDialog(context, model, playlistId),
                    );
                  case _PlaylistMenuAction.delete:
                    model.deletePlaylist(playlistId);
                }
              },
              itemBuilder: (context) => [
                PopupMenuItem(
                  value: _PlaylistMenuAction.rename,
                  child: Text(l10n.renamePlaylist),
                ),
                PopupMenuItem(
                  value: _PlaylistMenuAction.delete,
                  child: Text(l10n.deletePlaylist),
                ),
              ],
            ),
        ],
        const Spacer(),
        SoneIconButton(
          icon: Icons.shuffle_rounded,
          tooltip: l10n.shuffle,
          selected: model.shuffle,
          onPressed: tracks.isEmpty
              ? null
              : () => model.togglePlaylistShuffle(playlistId),
          size: 42,
          iconSize: 22,
        ),
        const SizedBox(width: SoneSpace.sm),
        playButton,
      ],
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!compact && onBack != null) ...[
          TextButton.icon(
            onPressed: onBack,
            icon: const Icon(Icons.arrow_back_rounded, size: 17),
            label: Text(l10n.backToPlaylists),
            style: TextButton.styleFrom(
              foregroundColor: SonePalette.muted,
              minimumSize: const Size(0, 32),
              padding: const EdgeInsets.symmetric(horizontal: SoneSpace.sm),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
          const SizedBox(height: SoneSpace.md),
        ],
        if (compact) ...[
          Center(
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(SoneRadius.panel),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.42),
                    blurRadius: 24,
                    offset: const Offset(0, 10),
                  ),
                ],
              ),
              child: PlaylistArtwork(
                tracks: tracks,
                size: 176,
                radius: SoneRadius.panel,
              ),
            ),
          ),
          const SizedBox(height: SoneSpace.lg),
          Semantics(
            header: true,
            child: Text(
              name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: SoneType.headline.copyWith(fontSize: 24),
            ),
          ),
          const SizedBox(height: SoneSpace.xs),
          Text(meta, style: SoneType.metadata),
          const SizedBox(height: SoneSpace.md),
          actionBar,
        ] else ...[
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            spacing: SoneSpace.lg,
            children: [
              PlaylistArtwork(
                tracks: tracks,
                size: 148,
                radius: SoneRadius.panel,
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: SoneSpace.sm,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: SoneType.headline,
                      ),
                    ),
                    Text(meta, style: SoneType.metadata),
                    const SizedBox(height: SoneSpace.xs),
                    actionBar,
                  ],
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

/// Opens a full-screen Spotify-style playlist view on compact screens that
/// supports interactive drag-down dismissal just like [NowPlayingPage].
Future<void> showPlaylistPage(
  BuildContext context,
  ShellController model,
  String playlistId,
) => openSoneSheetRoute<void>(
  context,
  (_) => PlaylistDetailPage(model: model, playlistId: playlistId),
);

/// Full-screen swipe-dismissible playlist view for phone/compact viewports.
final class PlaylistDetailPage extends StatefulWidget {
  const PlaylistDetailPage({
    required this.model,
    required this.playlistId,
    super.key,
  });

  final ShellController model;
  final String playlistId;

  @override
  State<PlaylistDetailPage> createState() => _PlaylistDetailPageState();
}

final class _PlaylistDetailPageState extends State<PlaylistDetailPage> {
  final _scrollController = ScrollController();
  bool _popScheduled = false;

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final model = widget.model;
    final playlistId = widget.playlistId;

    return ListenableBuilder(
      listenable: model,
      builder: (context, _) {
        if (!model.playlists.contains(playlistId)) {
          if (!_popScheduled) {
            _popScheduled = true;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && Navigator.of(context).canPop()) {
                Navigator.of(context).pop();
              }
            });
          }
          return const SizedBox.shrink();
        }
        final tracks = model.playlistTracks(playlistId);
        final hasCurrent = model.miniPlayerVisible;
        final scaler = MediaQuery.textScalerOf(context);
        final titleHeight = scaler.scale(15) * 1.2;
        final artistHeight = scaler.scale(13) * 1.2 + 2;
        final rowHeight = math.max(
          62.0,
          titleHeight + artistHeight + SoneSpace.lg,
        );
        final timeWidth = scaler.scale(14) * 3.5;

        return SoneSwipeDismissSheet(
          scrollController: _scrollController,
          overlay: hasCurrent
              ? Positioned(
                  left: SoneSpace.md,
                  right: SoneSpace.md,
                  bottom: SoneSpace.sm,
                  child: MiniPlayer(
                    model: model,
                    onOpen: () => openNowPlayingSheet(context, model),
                  ),
                )
              : null,
          child: CustomScrollView(
            controller: _scrollController,
            physics: const ClampingScrollPhysics(),
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(
                  SoneSpace.lg,
                  SoneSpace.sm,
                  SoneSpace.lg,
                  SoneSpace.lg,
                ),
                sliver: SliverToBoxAdapter(
                  child: PlaylistDetailHeader(
                    model: model,
                    playlistId: playlistId,
                    tracks: tracks,
                    compact: true,
                  ),
                ),
              ),
              if (tracks.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      SoneSpace.xl,
                      SoneSpace.md,
                      SoneSpace.xl,
                      hasCurrent ? 96.0 : SoneSpace.xl,
                    ),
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
                          if (model.canManagePlaylists) ...[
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
                        ],
                      ),
                    ),
                  ),
                )
              else
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(
                    SoneSpace.md,
                    0,
                    SoneSpace.md,
                    hasCurrent ? 96.0 : SoneSpace.lg,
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
                        compact: true,
                        selected: model.selectedId == track.id,
                        current: model.current?.id == track.id,
                        artistColumn: false,
                        timeColumn: false,
                        timeWidth: timeWidth,
                        playlistId: playlistId,
                        onPlay: () =>
                            model.playPlaylist(playlistId, initialIndex: index),
                      );
                    },
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

Future<String?> showCreatePlaylistDialog(
  BuildContext context,
  ShellController model, {
  ShellTrack? initialTrack,
}) => _showPlaylistNameDialog(
  context,
  title: AppLocalizations.of(context).createPlaylist,
  confirmLabel: AppLocalizations.of(context).createAction,
  onSubmit: (name) => model.createPlaylist(name, initialTrack: initialTrack),
);

Future<void> showRenamePlaylistDialog(
  BuildContext context,
  ShellController model,
  String playlistId,
) {
  final l10n = AppLocalizations.of(context);
  return _showPlaylistNameDialog(
    context,
    title: l10n.renamePlaylist,
    confirmLabel: l10n.saveAction,
    initialName: playlistName(l10n, playlistId, model),
    onSubmit: (name) {
      model.renamePlaylist(playlistId, name);
      return playlistId;
    },
  );
}

Future<String?> _showPlaylistNameDialog(
  BuildContext context, {
  required String title,
  required String confirmLabel,
  String initialName = '',
  required String? Function(String name) onSubmit,
}) {
  return showDialog<String>(
    context: context,
    builder: (_) => _PlaylistNameDialog(
      title: title,
      confirmLabel: confirmLabel,
      initialName: initialName,
      onSubmit: onSubmit,
    ),
  );
}

final class _PlaylistNameDialog extends StatefulWidget {
  const _PlaylistNameDialog({
    required this.title,
    required this.confirmLabel,
    required this.initialName,
    required this.onSubmit,
  });

  final String title;
  final String confirmLabel;
  final String initialName;
  final String? Function(String name) onSubmit;

  @override
  State<_PlaylistNameDialog> createState() => _PlaylistNameDialogState();
}

final class _PlaylistNameDialogState extends State<_PlaylistNameDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialName,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final result = widget.onSubmit(_controller.text);
    if (result != null) {
      FocusScope.of(context).unfocus();
      Navigator.of(context).pop(result);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return AlertDialog(
      backgroundColor: SonePalette.surface,
      title: Text(widget.title, style: SoneType.sectionTitle),
      content: TextField(
        controller: _controller,
        autofocus: true,
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          hintText: l10n.playlistNameHint,
          filled: true,
          fillColor: SonePalette.elevated,
          border: const OutlineInputBorder(
            borderRadius: BorderRadius.all(Radius.circular(SoneRadius.control)),
            borderSide: BorderSide(color: SonePalette.border),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            FocusScope.of(context).unfocus();
            Navigator.of(context).pop();
          },
          child: Text(l10n.cancelAction),
        ),
        FilledButton(onPressed: _submit, child: Text(widget.confirmLabel)),
      ],
    );
  }
}

/// Shows playlists to add [track] into, with an inline button to create a new playlist.
Future<void> showAddTrackToPlaylistSheet(
  BuildContext context,
  ShellController model,
  ShellTrack track,
) async {
  await showAddTracksToPlaylistSheet(context, model, [track]);
}

/// Shows playlists to add [tracks] into, with an inline button to create a new playlist.
Future<String?> showAddTracksToPlaylistSheet(
  BuildContext context,
  ShellController model,
  List<ShellTrack> tracks,
) async {
  if (tracks.isEmpty) return null;
  final compact = MediaQuery.sizeOf(context).width < 640;
  final l10n = AppLocalizations.of(context);
  final single = tracks.length == 1 ? tracks.single : null;
  String? addedPlaylistId;
  Widget buildBody(BuildContext sheetContext) {
    return ListenableBuilder(
      listenable: model,
      builder: (context, _) {
        final playlists = model.playlists;
        return Padding(
          padding: const EdgeInsets.fromLTRB(
            SoneSpace.lg,
            SoneSpace.xs,
            SoneSpace.lg,
            SoneSpace.lg,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.addToPlaylist,
                      style: SoneType.sectionTitle,
                    ),
                  ),
                  if (!compact)
                    SoneIconButton(
                      icon: Icons.close_rounded,
                      tooltip: l10n.close,
                      onPressed: () => Navigator.of(sheetContext).pop(),
                    ),
                ],
              ),
              const SizedBox(height: SoneSpace.sm),
              _CreatePlaylistRow(
                compact: compact,
                onTap: () async {
                  final createdId = await showCreatePlaylistDialog(
                    context,
                    model,
                    initialTrack: tracks.first,
                  );
                  if (createdId != null) {
                    if (tracks.length > 1) {
                      model.addTracksToPlaylist(createdId, tracks.skip(1));
                    }
                    addedPlaylistId = createdId;
                    if (sheetContext.mounted) {
                      Navigator.of(sheetContext).pop();
                    }
                  }
                },
              ),
              if (playlists.isNotEmpty) ...[
                const SizedBox(height: SoneSpace.xs),
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: playlists.length,
                    itemBuilder: (context, index) {
                      final id = playlists[index];
                      final included = tracks.every(
                        (track) => model.isTrackInPlaylist(id, track),
                      );
                      final playlistItems = model.playlistTracks(id);
                      return SoneTapCard(
                        onTap: () {
                          if (single != null && included) {
                            model.removeFromPlaylist(id, single);
                          } else {
                            model.addTracksToPlaylist(id, tracks);
                            addedPlaylistId = id;
                          }
                          Navigator.of(sheetContext).pop();
                        },
                        color: Colors.transparent,
                        radius: SoneRadius.control,
                        pressedScale: 0.985,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: SoneSpace.sm,
                            vertical: SoneSpace.xs,
                          ),
                          child: Row(
                            spacing: SoneSpace.md,
                            children: [
                              PlaylistArtwork(tracks: playlistItems, size: 42),
                              Expanded(
                                child: Text(
                                  playlistName(l10n, id, model),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: SoneType.title,
                                ),
                              ),
                              Icon(
                                included
                                    ? Icons.check_circle_rounded
                                    : Icons.add_circle_outline_rounded,
                                color: included
                                    ? SonePalette.of(context).accent
                                    : SonePalette.muted,
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  if (compact) {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: SonePalette.surface,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheetContext) => ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.7,
        ),
        child: buildBody(sheetContext),
      ),
    );
    return addedPlaylistId;
  }

  await showDialog<void>(
    context: context,
    builder: (dialogContext) => Dialog(
      backgroundColor: SonePalette.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(SoneRadius.panel),
        side: const BorderSide(color: SonePalette.border),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400, maxHeight: 480),
        child: Padding(
          padding: const EdgeInsets.only(top: SoneSpace.md),
          child: buildBody(dialogContext),
        ),
      ),
    ),
  );
  return addedPlaylistId;
}

/// Opens a picker modal to bulk-add library tracks to [playlistId].
Future<void> showPlaylistTrackPicker(
  BuildContext context,
  ShellController model,
  String playlistId,
) async {
  final compact = MediaQuery.sizeOf(context).width < 640;
  final widget = _PlaylistTrackPicker(
    model: model,
    playlistId: playlistId,
    compact: compact,
  );
  if (compact) {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: SonePalette.surface,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => FractionallySizedBox(heightFactor: 0.85, child: widget),
    );
    return;
  }
  await showDialog<void>(
    context: context,
    builder: (_) => Dialog(
      backgroundColor: SonePalette.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(SoneRadius.panel),
        side: const BorderSide(color: SonePalette.border),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520, maxHeight: 620),
        child: widget,
      ),
    ),
  );
}

final class _PlaylistTrackPicker extends StatefulWidget {
  const _PlaylistTrackPicker({
    required this.model,
    required this.playlistId,
    required this.compact,
  });

  final ShellController model;
  final String playlistId;
  final bool compact;

  @override
  State<_PlaylistTrackPicker> createState() => _PlaylistTrackPickerState();
}

final class _PlaylistTrackPickerState extends State<_PlaylistTrackPicker> {
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final model = widget.model;
    final allTracks = model.allTracks;
    final normalized = _query.trim().toLowerCase();
    final filtered = normalized.isEmpty
        ? allTracks
        : allTracks
              .where((t) {
                final text = '${t.title} ${t.artist} ${t.album}'.toLowerCase();
                return text.contains(normalized);
              })
              .toList(growable: false);

    return ListenableBuilder(
      listenable: model,
      builder: (context, _) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              SoneSpace.lg,
              SoneSpace.sm,
              SoneSpace.lg,
              SoneSpace.sm,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(l10n.addTracks, style: SoneType.sectionTitle),
                ),
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(l10n.doneAction),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: SoneSpace.lg),
            child: SoneSearchField(
              controller: _search,
              focusNode: _searchFocus,
              hint: l10n.searchHint,
              label: l10n.searchLibrary,
              clearLabel: l10n.clearSearch,
              onChanged: (value) => setState(() => _query = value),
            ),
          ),
          const SizedBox(height: SoneSpace.sm),
          Expanded(
            child: Builder(
              builder: (context) {
                final listContent = filtered.isEmpty
                    ? Center(
                        child: Text(l10n.noResults, style: SoneType.metadata),
                      )
                    : ListView.builder(
                        itemExtent: 58,
                        itemCount: filtered.length,
                        itemBuilder: (context, index) {
                          final track = filtered[index];
                          final added = model.isTrackInPlaylist(
                            widget.playlistId,
                            track,
                          );
                          return InkWell(
                            onTap: () {
                              if (added) {
                                model.removeFromPlaylist(
                                  widget.playlistId,
                                  track,
                                );
                              } else {
                                model.addToPlaylist(widget.playlistId, track);
                              }
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: SoneSpace.lg,
                              ),
                              child: Row(
                                spacing: SoneSpace.md,
                                children: [
                                  TrackArtwork(
                                    artwork: track.artwork,
                                    localPath: track.localPath,
                                    title: track.title,
                                    artist: track.artist,
                                    album: track.album,
                                    size: 40,
                                  ),
                                  Expanded(
                                    child: Column(
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          track.title.isEmpty
                                              ? l10n.untitledTrack
                                              : track.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: SoneType.title,
                                        ),
                                        Text(
                                          track.artist.isEmpty
                                              ? l10n.unknownArtist
                                              : track.artist,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: SoneType.caption,
                                        ),
                                      ],
                                    ),
                                  ),
                                  Icon(
                                    added
                                        ? Icons.check_circle_rounded
                                        : Icons.add_circle_outline_rounded,
                                    color: added
                                        ? SonePalette.of(context).accent
                                        : SonePalette.muted,
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      );
                if (!widget.compact) return listContent;
                return SoneSheetKeyboardPadding(
                  minBottom: SoneSpace.md,
                  closedSafeAreaGap: SoneSpace.sm,
                  keyboardSpacing: SoneSpace.sm,
                  child: listContent,
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
