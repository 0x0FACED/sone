import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/generated/app_localizations.dart';
import '../local/remote_artwork.dart';
import 'artwork.dart';
import 'components.dart';
import 'design.dart';
import 'model.dart';
import 'playlist_view.dart';

const _androidMediaPickerChannel = MethodChannel(
  'dev.sone.sone/android_storage',
);

/// Opens a bottom sheet (on compact screens) or dialog to edit track metadata
/// and custom cover artwork for a local track.
Future<void> showTrackEditor(
  BuildContext context,
  ShellController model,
  ShellTrack track,
) => showBatchTrackEditor(context, model, [track]);

/// Opens a bottom sheet or dialog to edit metadata and cover art for one or
/// more local tracks. Single-track mode also edits the track title.
Future<bool> showBatchTrackEditor(
  BuildContext context,
  ShellController model,
  List<ShellTrack> tracks,
) async {
  final editable = tracks.where(model.canEditTrack).toList(growable: false);
  if (editable.isEmpty) return false;
  final compact = MediaQuery.sizeOf(context).width < 640;
  bool saved = false;
  if (compact) {
    saved =
        await showModalBottomSheet<bool>(
          context: context,
          backgroundColor: SonePalette.surface,
          isScrollControlled: true,
          useSafeArea: true,
          showDragHandle: true,
          builder: (context) => SoneSheetKeyboardPadding(
            child: _TrackEditorSheet(model: model, tracks: editable),
          ),
        ) ??
        false;
    return saved;
  }
  saved =
      await showDialog<bool>(
        context: context,
        builder: (context) => Dialog(
          backgroundColor: SonePalette.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(SoneRadius.panel),
            side: const BorderSide(color: SonePalette.border),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: _TrackEditorSheet(
              model: model,
              tracks: editable,
              dialog: true,
            ),
          ),
        ),
      ) ??
      false;
  return saved;
}

final class _TrackEditorSheet extends StatefulWidget {
  const _TrackEditorSheet({
    required this.model,
    required this.tracks,
    this.dialog = false,
  });

  final ShellController model;
  final List<ShellTrack> tracks;
  final bool dialog;

  @override
  State<_TrackEditorSheet> createState() => _TrackEditorSheetState();
}

final class _TrackEditorSheetState extends State<_TrackEditorSheet> {
  bool get _isBatch => widget.tracks.length > 1;
  ShellTrack get _first => widget.tracks.first;

  late final TextEditingController _titleController = TextEditingController(
    text: _isBatch ? '' : _first.title,
  );
  late final TextEditingController _artistController = TextEditingController(
    text: _initialArtist(),
  );
  late final bool _hasCustomArtwork = widget.tracks.any(
    widget.model.hasCustomArtwork,
  );
  bool _artistDirty = false;
  Uint8List? _pendingArtwork;
  bool _clearArtwork = false;
  bool _saving = false;
  bool _pickingImage = false;
  String? _error;

  String _initialArtist() {
    if (!_isBatch) return _first.artist;
    final firstArtist = _first.artist;
    final same = widget.tracks.every((track) => track.artist == firstArtist);
    return same ? firstArtist : '';
  }

  @override
  void dispose() {
    _titleController.dispose();
    _artistController.dispose();
    super.dispose();
  }

  Future<void> _pickImage() async {
    if (_pickingImage || _saving) return;
    setState(() {
      _pickingImage = true;
      _error = null;
    });
    try {
      final path = await _pickImagePath();
      if (!mounted || path == null) return;
      final bytes = await File(path).readAsBytes();
      if (!mounted) return;
      if (!RemoteArtworkStore.isValidImageBytes(bytes)) {
        setState(() {
          _error = AppLocalizations.of(context).invalidCoverImage;
        });
        return;
      }
      setState(() {
        _pendingArtwork = bytes;
        _clearArtwork = false;
      });
    } on Object {
      if (mounted) {
        setState(() {
          _error = AppLocalizations.of(context).invalidCoverImage;
        });
      }
    } finally {
      if (mounted) setState(() => _pickingImage = false);
    }
  }

  static Future<String?> _pickImagePath() async {
    if (Platform.isAndroid) {
      return _androidMediaPickerChannel.invokeMethod<String>('pickImage');
    }
    if (Platform.isLinux) {
      for (final (cmd, args) in const [
        (
          'zenity',
          [
            '--file-selection',
            '--file-filter=Images | *.png *.jpg *.jpeg *.webp',
          ],
        ),
        (
          'kdialog',
          ['--getopenfilename', '.', '*.png *.jpg *.jpeg *.webp | Images'],
        ),
      ]) {
        try {
          final result = await Process.run(cmd, args);
          if (result.exitCode == 0) {
            final selected = (result.stdout as String).trim();
            if (selected.isNotEmpty) return selected;
          }
          return null;
        } on ProcessException {
          // Try next native file picker.
        }
      }
    }
    return null;
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final changedArt = _pendingArtwork != null || _clearArtwork;
      if (!_isBatch) {
        final track = _first;
        final path = track.localPath;
        if (changedArt && path != null) {
          invalidateTrackArtwork(path);
        }
        await widget.model.updateTrackMetadata(
          track,
          title: _titleController.text,
          artist: _artistController.text,
          artworkBytes: _pendingArtwork,
          clearArtwork: _clearArtwork,
        );
      } else {
        await widget.model.updateBatchTrackMetadata(
          widget.tracks,
          artist: _artistDirty ? _artistController.text : null,
          artworkBytes: _pendingArtwork,
          clearArtwork: _clearArtwork,
        );
      }
      if (mounted) Navigator.of(context).pop(true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final track = _first;
    final showReset =
        _pendingArtwork != null || (_hasCustomArtwork && !_clearArtwork);

    Widget preview;
    if (_pendingArtwork != null) {
      preview = ClipRRect(
        borderRadius: BorderRadius.circular(SoneRadius.control),
        child: Image.memory(
          _pendingArtwork!,
          width: 88,
          height: 88,
          fit: BoxFit.cover,
        ),
      );
    } else if (_clearArtwork) {
      preview = TrackArtwork(
        artwork: track.artwork,
        title: track.title,
        artist: track.artist,
        album: track.album,
        size: 88,
        radius: SoneRadius.control,
      );
    } else if (_isBatch) {
      preview = PlaylistArtwork(
        tracks: widget.tracks.take(4).toList(),
        size: 88,
        radius: SoneRadius.control,
      );
    } else {
      preview = TrackArtwork(
        artwork: track.artwork,
        localPath: track.localPath,
        title: track.title,
        artist: track.artist,
        album: track.album,
        size: 88,
        radius: SoneRadius.control,
        priority: true,
      );
    }

    return Padding(
      padding: EdgeInsets.fromLTRB(
        SoneSpace.xl,
        widget.dialog ? SoneSpace.xl : SoneSpace.xs,
        SoneSpace.xl,
        widget.dialog ? SoneSpace.xl : 0,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: SoneSpace.md,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    _isBatch
                        ? l10n.editTracks(widget.tracks.length)
                        : l10n.editTrack,
                    style: SoneType.sectionTitle,
                  ),
                ),
                if (widget.dialog)
                  SoneIconButton(
                    icon: Icons.close_rounded,
                    tooltip: l10n.close,
                    onPressed: () => Navigator.of(context).pop(),
                  ),
              ],
            ),
            Row(
              spacing: SoneSpace.md,
              children: [
                preview,
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: SoneSpace.xs,
                    children: [
                      OutlinedButton.icon(
                        onPressed: _pickingImage || _saving ? null : _pickImage,
                        icon: const Icon(Icons.image_outlined, size: 18),
                        label: Text(l10n.chooseCover),
                      ),
                      if (showReset)
                        TextButton.icon(
                          onPressed: _saving
                              ? null
                              : () => setState(() {
                                  _pendingArtwork = null;
                                  _clearArtwork = _hasCustomArtwork;
                                  _error = null;
                                }),
                          icon: const Icon(Icons.restore_rounded, size: 18),
                          label: Text(l10n.resetCover),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            if (_error != null)
              Text(
                _error!,
                style: SoneType.caption.copyWith(
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            if (!_isBatch)
              TextField(
                controller: _titleController,
                textInputAction: TextInputAction.next,
                decoration: InputDecoration(
                  labelText: l10n.trackTitleLabel,
                  filled: true,
                  fillColor: SonePalette.elevated,
                  border: const OutlineInputBorder(
                    borderRadius: BorderRadius.all(
                      Radius.circular(SoneRadius.control),
                    ),
                    borderSide: BorderSide(color: SonePalette.border),
                  ),
                ),
              ),
            TextField(
              controller: _artistController,
              onChanged: (_) => _artistDirty = true,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => unawaited(_save()),
              decoration: InputDecoration(
                labelText: l10n.trackArtistLabel,
                hintText: _isBatch && _initialArtist().isEmpty
                    ? l10n.batchArtistHint
                    : null,
                filled: true,
                fillColor: SonePalette.elevated,
                border: const OutlineInputBorder(
                  borderRadius: BorderRadius.all(
                    Radius.circular(SoneRadius.control),
                  ),
                  borderSide: BorderSide(color: SonePalette.border),
                ),
              ),
            ),
            const SizedBox(height: SoneSpace.xs),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              spacing: SoneSpace.sm,
              children: [
                TextButton(
                  onPressed: _saving ? null : () => Navigator.of(context).pop(),
                  child: Text(l10n.cancelAction),
                ),
                FilledButton(
                  onPressed: _saving ? null : () => unawaited(_save()),
                  child: Text(l10n.saveAction),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
