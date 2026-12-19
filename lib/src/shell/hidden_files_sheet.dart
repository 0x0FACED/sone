import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import '../local/local_library.dart';
import 'design.dart';

enum _HiddenFilter { all, duplicates, removed }

/// Shows the hidden duplicates and removed files cleanup modal.
Future<void> showHiddenFilesSheet(
  BuildContext context,
  LocalLibraryController localLibrary,
) async {
  final compact = MediaQuery.sizeOf(context).width < 640;
  final sheet = _HiddenFilesSheet(localLibrary: localLibrary, compact: compact);
  if (compact) {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: SonePalette.surface,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => FractionallySizedBox(heightFactor: 0.82, child: sheet),
    );
    return;
  }
  await showDialog<void>(
    context: context,
    builder: (_) => Dialog(
      backgroundColor: SonePalette.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(SoneRadius.panel),
        side: BorderSide(color: SonePalette.cardBorder),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 660),
        child: sheet,
      ),
    ),
  );
}

String _formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  if (unit == 0) return '${value.round()} ${units[unit]}';
  return '${value.toStringAsFixed(value >= 10 ? 0 : 1)} ${units[unit]}';
}

final class _HiddenFilesSheet extends StatefulWidget {
  const _HiddenFilesSheet({required this.localLibrary, required this.compact});

  final LocalLibraryController localLibrary;
  final bool compact;

  @override
  State<_HiddenFilesSheet> createState() => _HiddenFilesSheetState();
}

final class _HiddenFilesSheetState extends State<_HiddenFilesSheet> {
  _HiddenFilter _filter = _HiddenFilter.all;
  List<HiddenLocalFile> _items = const [];
  bool _busy = false;
  String? _statusMessage;

  @override
  void initState() {
    super.initState();
    widget.localLibrary.addListener(_refresh);
    _items = widget.localLibrary.listHiddenLocalFiles();
  }

  @override
  void dispose() {
    widget.localLibrary.removeListener(_refresh);
    super.dispose();
  }

  void _syncItems() {
    _items = widget.localLibrary.listHiddenLocalFiles();
    final hasDuplicates = _items.any(
      (item) => item.kind == HiddenLocalFileKind.duplicate,
    );
    final hasRemoved = _items.any(
      (item) => item.kind == HiddenLocalFileKind.removed,
    );
    if (!(hasDuplicates && hasRemoved) ||
        (_filter == _HiddenFilter.duplicates && !hasDuplicates) ||
        (_filter == _HiddenFilter.removed && !hasRemoved)) {
      _filter = _HiddenFilter.all;
    }
  }

  void _refresh() {
    if (!mounted) return;
    setState(_syncItems);
  }

  List<HiddenLocalFile> get _filtered => switch (_filter) {
    _HiddenFilter.all => _items,
    _HiddenFilter.duplicates =>
      _items
          .where((item) => item.kind == HiddenLocalFileKind.duplicate)
          .toList(growable: false),
    _HiddenFilter.removed =>
      _items
          .where((item) => item.kind == HiddenLocalFileKind.removed)
          .toList(growable: false),
  };

  int _totalBytes(List<HiddenLocalFile> items) {
    var total = 0;
    for (final item in items) {
      if (item.existsOnDisk) total += item.sizeBytes;
    }
    return total;
  }

  Future<void> _restore(HiddenLocalFile item) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _statusMessage = null;
    });
    try {
      await widget.localLibrary.restoreHiddenLocalFile(item.path);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _syncItems();
        });
      }
    }
  }

  Future<void> _confirmAndDelete(List<HiddenLocalFile> targets) async {
    if (_busy || targets.isEmpty) return;
    final l10n = AppLocalizations.of(context);
    final totalSize = _formatBytes(_totalBytes(targets));
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: SonePalette.elevated,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(SoneRadius.panel),
        ),
        title: Text(l10n.hiddenDeleteConfirmTitle),
        content: Text(l10n.hiddenDeleteConfirmBody(targets.length, totalSize)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(l10n.syncPairingReject),
          ),
          FilledButton(
            key: const ValueKey('hidden-delete-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(l10n.hiddenDeleteAction),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _statusMessage = null;
    });
    try {
      final result = await widget.localLibrary.deleteHiddenLocalFiles({
        for (final item in targets) item.path,
      });
      if (mounted) {
        setState(() {
          _statusMessage = result.failed > 0
              ? l10n.hiddenDeletePartial(result.deleted, result.failed)
              : l10n.hiddenDeleteDone(result.deleted);
          _syncItems();
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final palette = SonePalette.of(context);
    final theme = Theme.of(context);
    final filtered = _filtered;
    final hasDuplicates = _items.any(
      (item) => item.kind == HiddenLocalFileKind.duplicate,
    );
    final hasRemoved = _items.any(
      (item) => item.kind == HiddenLocalFileKind.removed,
    );
    final totalBytes = _totalBytes(filtered);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            SoneSpace.lg,
            widget.compact ? SoneSpace.xs : SoneSpace.lg,
            SoneSpace.md,
            SoneSpace.sm,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.hiddenFilesTitle,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      filtered.isEmpty
                          ? l10n.hiddenFilesEmptySubtitle
                          : l10n.hiddenFilesSummary(
                              filtered.length,
                              _formatBytes(totalBytes),
                            ),
                      style: SoneType.caption.copyWith(color: SonePalette.dim),
                    ),
                  ],
                ),
              ),
              if (!widget.compact)
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
            ],
          ),
        ),
        if (hasDuplicates && hasRemoved)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              SoneSpace.lg,
              0,
              SoneSpace.lg,
              SoneSpace.sm,
            ),
            child: Wrap(
              spacing: SoneSpace.xs,
              children: [
                ChoiceChip(
                  label: Text(l10n.hiddenFilterAll(_items.length)),
                  selected: _filter == _HiddenFilter.all,
                  onSelected: (_) =>
                      setState(() => _filter = _HiddenFilter.all),
                ),
                ChoiceChip(
                  label: Text(
                    l10n.hiddenFilterDuplicates(
                      _items
                          .where((e) => e.kind == HiddenLocalFileKind.duplicate)
                          .length,
                    ),
                  ),
                  selected: _filter == _HiddenFilter.duplicates,
                  onSelected: (_) =>
                      setState(() => _filter = _HiddenFilter.duplicates),
                ),
                ChoiceChip(
                  label: Text(
                    l10n.hiddenFilterRemoved(
                      _items
                          .where((e) => e.kind == HiddenLocalFileKind.removed)
                          .length,
                    ),
                  ),
                  selected: _filter == _HiddenFilter.removed,
                  onSelected: (_) =>
                      setState(() => _filter = _HiddenFilter.removed),
                ),
              ],
            ),
          ),
        if (_statusMessage != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              SoneSpace.lg,
              0,
              SoneSpace.lg,
              SoneSpace.sm,
            ),
            child: Text(
              _statusMessage!,
              style: SoneType.caption.copyWith(color: palette.accent),
            ),
          ),
        const Divider(height: 1, color: SonePalette.border),
        Expanded(
          child: filtered.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(SoneSpace.xl),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.check_circle_outline_rounded,
                          size: 36,
                          color: SonePalette.dim,
                        ),
                        const SizedBox(height: SoneSpace.md),
                        Text(
                          l10n.hiddenFilesEmpty,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: SonePalette.muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.symmetric(vertical: SoneSpace.xs),
                  itemCount: filtered.length,
                  separatorBuilder: (_, _) => const Divider(
                    height: 1,
                    indent: SoneSpace.lg,
                    endIndent: SoneSpace.lg,
                    color: SonePalette.fieldBorder,
                  ),
                  itemBuilder: (context, index) {
                    final item = filtered[index];
                    final isDuplicate =
                        item.kind == HiddenLocalFileKind.duplicate;
                    return Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: SoneSpace.lg,
                        vertical: SoneSpace.sm,
                      ),
                      child: Row(
                        children: [
                          Icon(
                            isDuplicate
                                ? Icons.layers_outlined
                                : Icons.visibility_off_outlined,
                            size: 18,
                            color: item.existsOnDisk
                                ? SonePalette.muted
                                : SonePalette.dim,
                          ),
                          const SizedBox(width: SoneSpace.md),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  item.displayTitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  [
                                    isDuplicate
                                        ? l10n.hiddenKindDuplicate
                                        : l10n.hiddenKindRemoved,
                                    if (item.existsOnDisk)
                                      _formatBytes(item.sizeBytes)
                                    else
                                      l10n.hiddenMissingOnDisk,
                                    if (item.artist.trim().isNotEmpty)
                                      item.artist.trim(),
                                  ].join(' · '),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: SoneType.caption.copyWith(
                                    color: SonePalette.dim,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            key: ValueKey('hidden-restore-${item.path}'),
                            tooltip: l10n.hiddenRestoreAction,
                            onPressed: _busy ? null : () => _restore(item),
                            icon: const Icon(Icons.restore_rounded, size: 18),
                          ),
                          IconButton(
                            key: ValueKey('hidden-delete-${item.path}'),
                            tooltip: l10n.hiddenDeleteAction,
                            onPressed: _busy
                                ? null
                                : () => _confirmAndDelete([item]),
                            icon: Icon(
                              Icons.delete_outline_rounded,
                              size: 18,
                              color: theme.colorScheme.error,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
        if (filtered.isNotEmpty) ...[
          const Divider(height: 1, color: SonePalette.border),
          Padding(
            padding: const EdgeInsets.all(SoneSpace.lg),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    l10n.hiddenFilesSummary(
                      filtered.length,
                      _formatBytes(totalBytes),
                    ),
                    style: SoneType.caption.copyWith(color: SonePalette.muted),
                  ),
                ),
                FilledButton.icon(
                  key: const ValueKey('hidden-delete-all'),
                  style: FilledButton.styleFrom(
                    backgroundColor: theme.colorScheme.error,
                    foregroundColor: Colors.white,
                  ),
                  onPressed: _busy ? null : () => _confirmAndDelete(filtered),
                  icon: const Icon(Icons.delete_sweep_rounded, size: 18),
                  label: Text(l10n.hiddenDeleteAllAction),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}
