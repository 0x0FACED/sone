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

const _androidMediaPickerChannel = MethodChannel(
  'dev.sone.sone/android_storage',
);

/// Opens a bottom sheet (on compact screens) or dialog to edit track metadata
/// and custom cover artwork for a local track.
Future<void> showTrackEditor(
  BuildContext context,
  ShellController model,
  ShellTrack track,
) async {
  if (!model.canEditTrack(track)) return;
  final compact = MediaQuery.sizeOf(context).width < 640;
  if (compact) {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: SonePalette.surface,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (context) => _TrackEditorSheet(model: model, track: track),
    );
    return;
  }
  await showDialog<void>(
    context: context,
    builder: (context) => Dialog(
      backgroundColor: SonePalette.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(SoneRadius.panel),
        side: const BorderSide(color: SonePalette.border),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: _TrackEditorSheet(model: model, track: track, dialog: true),
      ),
    ),
  );
}

final class _TrackEditorSheet extends StatefulWidget {
  const _TrackEditorSheet({
    required this.model,
    required this.track,
    this.dialog = false,
  });

  final ShellController model;
  final ShellTrack track;
  final bool dialog;

  @override
  State<_TrackEditorSheet> createState() => _TrackEditorSheetState();
}

final class _TrackEditorSheetState extends State<_TrackEditorSheet> {
  late final TextEditingController _titleController = TextEditingController(
    text: widget.track.title,
  );
  late final TextEditingController _artistController = TextEditingController(
    text: widget.track.artist,
  );
  late final bool _hasCustomArtwork = widget.model.hasCustomArtwork(
    widget.track,
  );
  Uint8List? _pendingArtwork;
  bool _clearArtwork = false;
  bool _saving = false;
  bool _pickingImage = false;
  String? _error;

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
      final track = widget.track;
      final path = track.localPath;
      final changedArt = _pendingArtwork != null || _clearArtwork;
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
      if (mounted) Navigator.of(context).pop();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final track = widget.track;
    final viewInsets = widget.dialog
        ? 0.0
        : MediaQuery.viewInsetsOf(context).bottom;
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
        SoneSpace.xl + viewInsets,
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
                  child: Text(l10n.editTrack, style: SoneType.sectionTitle),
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
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => unawaited(_save()),
              decoration: InputDecoration(
                labelText: l10n.trackArtistLabel,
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
