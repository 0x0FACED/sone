import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import '../local/local_library.dart';
import 'components.dart';
import 'design.dart';
import 'model.dart';

/// Compact notice banner shown in the library when similar duplicates are found.
final class DuplicatesNoticeBanner extends StatelessWidget {
  const DuplicatesNoticeBanner({
    required this.count,
    required this.onReview,
    super.key,
  });

  final int count;
  final VoidCallback onReview;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return SoneSurface(
      color: SonePalette.elevated,
      radius: SoneRadius.control,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: SoneSpace.md,
          vertical: SoneSpace.sm,
        ),
        child: Row(
          spacing: SoneSpace.sm,
          children: [
            Icon(
              Icons.layers_outlined,
              size: 18,
              color: SonePalette.of(context).accent,
            ),
            Expanded(
              child: Text(
                l10n.duplicatesFound(count),
                style: SoneType.caption.copyWith(color: SonePalette.foreground),
              ),
            ),
            TextButton(onPressed: onReview, child: Text(l10n.reviewDuplicates)),
          ],
        ),
      ),
    );
  }
}

/// Interactive review modal for resolving similar duplicate track groups.
Future<void> showDuplicatesReviewSheet(
  BuildContext context,
  ShellController model,
) async {
  final compact = MediaQuery.sizeOf(context).width < 640;
  final widget = _DuplicatesReviewSheet(model: model, compact: compact);
  if (compact) {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: SonePalette.surface,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => FractionallySizedBox(heightFactor: 0.78, child: widget),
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
        constraints: const BoxConstraints(maxWidth: 540, maxHeight: 640),
        child: widget,
      ),
    ),
  );
}

final class _DuplicatesReviewSheet extends StatefulWidget {
  const _DuplicatesReviewSheet({required this.model, required this.compact});

  final ShellController model;
  final bool compact;

  @override
  State<_DuplicatesReviewSheet> createState() => _DuplicatesReviewSheetState();
}

final class _DuplicatesReviewSheetState extends State<_DuplicatesReviewSheet> {
  final Map<String, String> _selectedKeepPaths = {};

  String _formatSize(int bytes) {
    if (bytes <= 0) return '—';
    final mb = bytes / (1024 * 1024);
    if (mb >= 0.1) return '${mb.toStringAsFixed(1)} MB';
    return '${(bytes / 1024).round()} KB';
  }

  String _fileBasename(String path) {
    final index = path.lastIndexOf('/');
    final winIndex = path.lastIndexOf('\\');
    final split = index > winIndex ? index : winIndex;
    return split >= 0 ? path.substring(split + 1) : path;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final model = widget.model;
    return ListenableBuilder(
      listenable: model,
      builder: (context, _) {
        final groups = model.pendingDuplicateGroups;
        if (groups.isEmpty) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && Navigator.of(context).canPop()) {
              Navigator.of(context).pop();
            }
          });
        }
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                SoneSpace.lg,
                SoneSpace.sm,
                SoneSpace.sm,
                SoneSpace.xs,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.duplicatesTitle,
                      style: SoneType.sectionTitle,
                    ),
                  ),
                  SoneIconButton(
                    icon: Icons.close_rounded,
                    tooltip: l10n.close,
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                SoneSpace.lg,
                0,
                SoneSpace.lg,
                SoneSpace.md,
              ),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(l10n.duplicatesSubtitle, style: SoneType.metadata),
              ),
            ),
            Expanded(
              child: ListView.separated(
                padding: const EdgeInsets.fromLTRB(
                  SoneSpace.lg,
                  0,
                  SoneSpace.lg,
                  SoneSpace.lg,
                ),
                itemCount: groups.length,
                separatorBuilder: (_, _) =>
                    const SizedBox(height: SoneSpace.md),
                itemBuilder: (context, index) {
                  final group = groups[index];
                  final selected =
                      _selectedKeepPaths[group.groupKey] ??
                      group.recommendedKeepPath;
                  return _DuplicateGroupCard(
                    group: group,
                    selectedPath: selected,
                    formatSize: _formatSize,
                    fileBasename: _fileBasename,
                    onSelect: (path) => setState(
                      () => _selectedKeepPaths[group.groupKey] = path,
                    ),
                    onKeepSelected: () =>
                        model.keepOnlyDuplicateCandidate(group, selected),
                    onKeepAll: () => model.keepDuplicateGroup(group),
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }
}

final class _DuplicateGroupCard extends StatelessWidget {
  const _DuplicateGroupCard({
    required this.group,
    required this.selectedPath,
    required this.formatSize,
    required this.fileBasename,
    required this.onSelect,
    required this.onKeepSelected,
    required this.onKeepAll,
  });

  final DuplicateGroup group;
  final String selectedPath;
  final String Function(int bytes) formatSize;
  final String Function(String path) fileBasename;
  final ValueChanged<String> onSelect;
  final VoidCallback onKeepSelected;
  final VoidCallback onKeepAll;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final lead = group.candidates.first.track;
    final header = lead.title.isEmpty
        ? fileBasename(group.candidates.first.path)
        : lead.artist.isEmpty
        ? lead.title
        : '${lead.artist} — ${lead.title}';

    return SoneSurface(
      color: SonePalette.elevated,
      radius: SoneRadius.control,
      child: Padding(
        padding: const EdgeInsets.all(SoneSpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: SoneSpace.sm,
          children: [
            Text(
              header,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: SoneType.title,
            ),
            for (final candidate in group.candidates)
              InkWell(
                onTap: () => onSelect(candidate.path),
                borderRadius: BorderRadius.circular(SoneRadius.artwork),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: SoneSpace.xs,
                    vertical: SoneSpace.xs,
                  ),
                  child: Row(
                    spacing: SoneSpace.sm,
                    children: [
                      Icon(
                        selectedPath == candidate.path
                            ? Icons.radio_button_checked_rounded
                            : Icons.radio_button_off_rounded,
                        size: 20,
                        color: selectedPath == candidate.path
                            ? SonePalette.of(context).accent
                            : SonePalette.muted,
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              fileBasename(candidate.path),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: SoneType.body,
                            ),
                            Text(
                              '${formatDuration(candidate.track.duration)} · ${formatSize(candidate.size)} · ${candidate.path}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: SoneType.caption,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: SoneSpace.sm,
              runSpacing: SoneSpace.xs,
              children: [
                TextButton(
                  onPressed: onKeepAll,
                  child: Text(l10n.keepAllCopies),
                ),
                FilledButton(
                  onPressed: onKeepSelected,
                  child: Text(l10n.keepSelectedCopy),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
