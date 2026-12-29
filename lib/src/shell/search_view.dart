import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import '../discovery/external_search_controller.dart';
import '../discovery/yt_dlp_discovery.dart';
import 'components.dart';
import 'design.dart';
import 'lyrics_view.dart' show SoneSegmentedTabs;

/// Online discovery, temporary preview playback, and explicit library downloads.
final class SearchView extends StatefulWidget {
  const SearchView({
    required this.compact,
    this.controller,
    this.currentLocalPath,
    this.onOpenProxySettings,
    super.key,
  });

  final bool compact;
  final ExternalSearchController? controller;
  final String? currentLocalPath;
  final VoidCallback? onOpenProxySettings;

  @override
  State<SearchView> createState() => _SearchViewState();
}

final class _SearchViewState extends State<SearchView> {
  final _textController = TextEditingController();
  final _focusNode = FocusNode(debugLabel: 'External search');

  @override
  void initState() {
    super.initState();
    final initialQuery = widget.controller?.query ?? '';
    if (initialQuery.isNotEmpty) {
      _textController.text = initialQuery;
    }
  }

  @override
  void didUpdateWidget(SearchView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final controllerQuery = widget.controller?.query ?? '';
    if (oldWidget.controller != widget.controller &&
        controllerQuery != _textController.text) {
      _textController.text = controllerQuery;
    }
  }

  @override
  void dispose() {
    _textController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _submit() {
    final controller = widget.controller;
    if (controller == null) return;
    _focusNode.unfocus();
    controller.search(_textController.text);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final pad = widget.compact ? SoneSpace.lg : SoneSpace.xl;
    final controller = widget.controller;

    if (controller == null || !controller.isSupported) {
      return _SearchNotice(
        pad: pad,
        compact: widget.compact,
        title: l10n.search,
        icon: Icons.desktop_windows_outlined,
        headline: l10n.searchUnavailableTitle,
        body: l10n.searchUnavailableHint,
      );
    }

    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(pad, pad, pad, SoneSpace.md),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: SoneSpace.md,
                children: [
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: SoneSpace.md,
                    runSpacing: SoneSpace.sm,
                    children: [
                      Semantics(
                        header: true,
                        child: Text(
                          l10n.search,
                          style: widget.compact
                              ? SoneType.headline.copyWith(fontSize: 25)
                              : SoneType.headline,
                        ),
                      ),
                      Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: SoneSpace.sm,
                        children: [
                          if (widget.onOpenProxySettings != null)
                            SoneIconButton(
                              key: const ValueKey('search-proxy-button'),
                              icon: Icons.hub_outlined,
                              selected:
                                  controller.proxyPrefs.enabled &&
                                  controller.proxyPrefs.isValid,
                              tooltip:
                                  controller.proxyPrefs.enabled &&
                                      controller.proxyPrefs.isValid
                                  ? l10n.proxyActiveBadge(
                                      controller.proxyPrefs.summaryLabel,
                                    )
                                  : l10n.proxyConfigureAction,
                              onPressed: widget.onOpenProxySettings,
                              size: 36,
                              iconSize: 18,
                            ),
                          if (controller.supportedSources.length > 1)
                            SizedBox(
                              width: 220,
                              child: SoneSegmentedTabs<ExternalSearchSource>(
                                options: [
                                  if (controller.supportedSources.contains(
                                    ExternalSearchSource.youtube,
                                  ))
                                    (
                                      value: ExternalSearchSource.youtube,
                                      label: l10n.searchSourceYoutube,
                                      key: const ValueKey(
                                        'search-source-youtube',
                                      ),
                                    ),
                                  if (controller.supportedSources.contains(
                                    ExternalSearchSource.soundcloud,
                                  ))
                                    (
                                      value: ExternalSearchSource.soundcloud,
                                      label: l10n.searchSourceSoundcloud,
                                      key: const ValueKey(
                                        'search-source-soundcloud',
                                      ),
                                    ),
                                ],
                                selected: controller.source,
                                onSelect: (source) {
                                  _focusNode.unfocus();
                                  controller.setSource(
                                    source,
                                    query: _textController.text,
                                  );
                                },
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                  Row(
                    spacing: SoneSpace.sm,
                    children: [
                      Expanded(
                        child: SoneSearchField(
                          key: const ValueKey('external-search-field'),
                          controller: _textController,
                          focusNode: _focusNode,
                          hint: l10n.searchExternalHint(
                            _sourceLabel(l10n, controller.source),
                          ),
                          label: l10n.search,
                          clearLabel: l10n.clearSearch,
                          onChanged: (value) {
                            if (value.trim().isEmpty &&
                                controller.query.isNotEmpty) {
                              controller.clearSearch();
                            }
                          },
                          onSubmitted: (_) => _submit(),
                        ),
                      ),
                      FilledButton(
                        key: const ValueKey('external-search-submit'),
                        onPressed: controller.isSearching ? null : _submit,
                        style: FilledButton.styleFrom(
                          minimumSize: const Size(0, 40),
                          padding: const EdgeInsets.symmetric(
                            horizontal: SoneSpace.md,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(
                              SoneRadius.control,
                            ),
                          ),
                        ),
                        child: Text(l10n.searchAction),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (controller.isSearching)
              const LinearProgressIndicator(minHeight: 2)
            else
              const Divider(height: 1),
            Expanded(child: _buildBody(context, l10n, controller, pad)),
          ],
        );
      },
    );
  }

  Widget _buildBody(
    BuildContext context,
    AppLocalizations l10n,
    ExternalSearchController controller,
    double pad,
  ) {
    final status = controller.toolStatus;
    if (status == ExternalToolStatus.missing ||
        status == ExternalToolStatus.unavailable) {
      final missingTool = status == ExternalToolStatus.missing;
      return _CenteredInfo(
        icon: missingTool ? Icons.terminal_rounded : Icons.cloud_off_rounded,
        headline: missingTool
            ? l10n.searchMissingToolTitle
            : l10n.searchUnavailableTitle,
        body: missingTool
            ? l10n.searchMissingToolHint
            : l10n.searchAvailabilityFailed,
        actionLabel: l10n.searchCheckAgain,
        onAction: () {
          _focusNode.unfocus();
          controller.checkAvailability(query: _textController.text);
        },
      );
    }

    final checking = status == ExternalToolStatus.checking;
    if (checking || (controller.isSearching && controller.results.isEmpty)) {
      return Center(
        child: Padding(
          padding: EdgeInsets.all(pad),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: SoneSpace.md,
            children: [
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2.2),
              ),
              Text(
                checking
                    ? l10n.searchCheckingAvailability
                    : l10n.searchSearching,
                style: SoneType.metadata,
              ),
            ],
          ),
        ),
      );
    }

    if (controller.searchError != null && controller.results.isEmpty) {
      return _CenteredInfo(
        icon: Icons.cloud_off_rounded,
        headline: l10n.searchFailed,
        body: controller.searchError!,
        actionLabel: l10n.lyricsRetry,
        onAction: _submit,
        secondaryActionLabel: widget.onOpenProxySettings != null
            ? l10n.proxyConfigureAction
            : null,
        onSecondaryAction: widget.onOpenProxySettings,
      );
    }

    if (controller.results.isEmpty) {
      if (controller.hasSearched) {
        return _CenteredInfo(
          icon: Icons.search_off_rounded,
          headline: l10n.searchNoResults,
          body: l10n.searchNoResultsHint,
        );
      }
      return _CenteredInfo(
        icon: Icons.travel_explore_rounded,
        headline: l10n.searchEmptyPromptTitle,
        body: l10n.searchEmptyPromptHint(_sourceLabel(l10n, controller.source)),
      );
    }

    return ListView.builder(
      padding: EdgeInsets.fromLTRB(pad, SoneSpace.sm, pad, SoneSpace.xxl),
      itemCount: controller.results.length,
      itemBuilder: (context, index) {
        final item = controller.results[index];
        final task = controller.stateFor(item.id);
        final isPlayingThis =
            task.downloadedPath != null &&
            task.downloadedPath == widget.currentLocalPath;
        return _ExternalResultRow(
          key: ValueKey('external-result-${item.id}'),
          item: item,
          task: task,
          preview: controller.previewStateFor(item.id),
          active: isPlayingThis,
          onPlay: () {
            if (controller.previewStateFor(item.id) != null) {
              controller.cancelPreview(item.id);
            } else {
              controller.playResult(item);
            }
          },
          onDownload: () {
            if (controller.stateFor(item.id).status ==
                ExternalItemTaskStatus.downloading) {
              controller.cancelItem(item.id);
            } else {
              controller.downloadResult(item);
            }
          },
        );
      },
    );
  }
}

String _sourceLabel(AppLocalizations l10n, ExternalSearchSource source) =>
    switch (source) {
      ExternalSearchSource.youtube => l10n.searchSourceYoutube,
      ExternalSearchSource.soundcloud => l10n.searchSourceSoundcloud,
    };

final class _ExternalResultRow extends StatefulWidget {
  const _ExternalResultRow({
    required this.item,
    required this.task,
    required this.preview,
    required this.active,
    required this.onPlay,
    required this.onDownload,
    super.key,
  });

  final ExternalTrackResult item;
  final ExternalItemTaskState task;
  final ExternalItemTaskState? preview;
  final bool active;
  final VoidCallback onPlay;
  final VoidCallback onDownload;

  @override
  State<_ExternalResultRow> createState() => _ExternalResultRowState();
}

final class _ExternalResultRowState extends State<_ExternalResultRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final accent = SonePalette.of(context);
    final item = widget.item;
    final task = widget.task;
    final preview = widget.preview;
    final isPreviewLoading = preview != null;
    final isDownloading = task.status == ExternalItemTaskStatus.downloading;
    final isDownloaded = task.status == ExternalItemTaskStatus.downloaded;
    final isFailed = task.status == ExternalItemTaskStatus.failed;
    final sourceLabel = _sourceLabel(l10n, item.source);

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: widget.onPlay,
          borderRadius: BorderRadius.circular(SoneRadius.control),
          hoverColor: SonePalette.hover.withValues(alpha: 0.55),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: SoneSpace.sm,
              vertical: SoneSpace.xs + 2,
            ),
            child: Row(
              spacing: SoneSpace.md,
              children: [
                _ThumbnailTile(
                  url: item.thumbnailUrl,
                  hovered: _hovered,
                  loading: isPreviewLoading,
                  progress: preview?.progress,
                  active: widget.active,
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        item.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: SoneType.body.copyWith(
                          color: widget.active
                              ? accent.accent
                              : SonePalette.foreground,
                          fontWeight: widget.active
                              ? FontWeight.w600
                              : FontWeight.w500,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        isFailed
                            ? l10n.searchDownloadFailed
                            : item.artist.isNotEmpty
                            ? '${item.artist} · $sourceLabel'
                            : sourceLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: SoneType.caption.copyWith(
                          color: isFailed
                              ? Theme.of(context).colorScheme.error
                              : SonePalette.muted,
                        ),
                      ),
                    ],
                  ),
                ),
                if (item.duration > Duration.zero)
                  Text(
                    _formatDuration(item.duration),
                    style: SoneType.caption.copyWith(
                      color: SonePalette.dim,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                if (isPreviewLoading)
                  SoneIconButton(
                    icon: Icons.close_rounded,
                    tooltip: l10n.searchCancelDownload,
                    onPressed: widget.onPlay,
                    size: 32,
                    iconSize: 16,
                  )
                else
                  SoneIconButton(
                    icon: Icons.play_arrow_rounded,
                    tooltip: l10n.play,
                    onPressed: widget.onPlay,
                    size: 32,
                    iconSize: 18,
                  ),
                if (isDownloading)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 4,
                    children: [
                      SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          value: task.progress,
                          strokeWidth: 2,
                        ),
                      ),
                      SoneIconButton(
                        icon: Icons.close_rounded,
                        tooltip: l10n.searchCancelDownload,
                        onPressed: widget.onDownload,
                        size: 32,
                        iconSize: 16,
                      ),
                    ],
                  )
                else if (isDownloaded)
                  Tooltip(
                    message: l10n.searchDownloaded,
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: Icon(
                        Icons.check_circle_rounded,
                        size: 18,
                        color: accent.accent,
                      ),
                    ),
                  )
                else
                  SoneIconButton(
                    key: ValueKey('external-download-${item.id}'),
                    icon: Icons.download_rounded,
                    tooltip: l10n.searchDownloadToLibrary,
                    onPressed: widget.onDownload,
                    size: 32,
                    iconSize: 18,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

final class _ThumbnailTile extends StatelessWidget {
  const _ThumbnailTile({
    required this.url,
    required this.hovered,
    required this.loading,
    required this.progress,
    required this.active,
  });

  final String? url;
  final bool hovered;
  final bool loading;
  final double? progress;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final accent = SonePalette.of(context);
    return ClipRRect(
      borderRadius: BorderRadius.circular(SoneRadius.artwork),
      child: SizedBox(
        width: 40,
        height: 40,
        child: Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(
              color: SonePalette.elevated,
              child: url != null
                  ? Image.network(
                      url!,
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => const Icon(
                        Icons.music_note_rounded,
                        size: 18,
                        color: SonePalette.dim,
                      ),
                    )
                  : const Icon(
                      Icons.music_note_rounded,
                      size: 18,
                      color: SonePalette.dim,
                    ),
            ),
            if (loading)
              ColoredBox(
                color: SonePalette.artworkOverlay,
                child: Center(
                  child: SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      value: progress,
                      strokeWidth: 2,
                      color: accent.accent,
                    ),
                  ),
                ),
              )
            else if (hovered || active)
              ColoredBox(
                color: SonePalette.artworkOverlay,
                child: Icon(
                  active ? Icons.equalizer_rounded : Icons.play_arrow_rounded,
                  size: 18,
                  color: active ? accent.accent : SonePalette.foreground,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

final class _SearchNotice extends StatelessWidget {
  const _SearchNotice({
    required this.pad,
    required this.compact,
    required this.title,
    required this.icon,
    required this.headline,
    required this.body,
  });

  final double pad;
  final bool compact;
  final String title;
  final IconData icon;
  final String headline;
  final String body;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(pad, pad, pad, SoneSpace.md),
          child: Semantics(
            header: true,
            child: Text(
              title,
              style: compact
                  ? SoneType.headline.copyWith(fontSize: 25)
                  : SoneType.headline,
            ),
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: _CenteredInfo(icon: icon, headline: headline, body: body),
        ),
      ],
    );
  }
}

final class _CenteredInfo extends StatelessWidget {
  const _CenteredInfo({
    required this.icon,
    required this.headline,
    required this.body,
    this.actionLabel,
    this.onAction,
    this.secondaryActionLabel,
    this.onSecondaryAction,
  });

  final IconData icon;
  final String headline;
  final String body;
  final String? actionLabel;
  final VoidCallback? onAction;
  final String? secondaryActionLabel;
  final VoidCallback? onSecondaryAction;

  @override
  Widget build(BuildContext context) {
    final hasPrimary = actionLabel != null && onAction != null;
    final hasSecondary =
        secondaryActionLabel != null && onSecondaryAction != null;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(SoneSpace.xl),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 36, color: SonePalette.dim),
              const SizedBox(height: SoneSpace.md),
              Text(
                headline,
                textAlign: TextAlign.center,
                style: SoneType.body.copyWith(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: SoneSpace.xs),
              Text(body, textAlign: TextAlign.center, style: SoneType.metadata),
              if (hasPrimary || hasSecondary) ...[
                const SizedBox(height: SoneSpace.md),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: SoneSpace.sm,
                  runSpacing: SoneSpace.sm,
                  children: [
                    if (hasPrimary)
                      OutlinedButton.icon(
                        onPressed: onAction,
                        icon: const Icon(Icons.refresh_rounded, size: 16),
                        label: Text(actionLabel!),
                      ),
                    if (hasSecondary)
                      OutlinedButton.icon(
                        key: const ValueKey('search-error-proxy-button'),
                        onPressed: onSecondaryAction,
                        icon: const Icon(Icons.hub_outlined, size: 16),
                        label: Text(secondaryActionLabel!),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

String _formatDuration(Duration duration) {
  final totalSeconds = duration.inSeconds;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  if (hours > 0) {
    return '$hours:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}
