import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import '../local/local_library.dart';
import 'components.dart';
import 'design.dart';

Future<void> showAddLocalFolderDialog(
  BuildContext context,
  LocalLibraryController localLibrary,
) => showDialog<void>(
  context: context,
  builder: (context) => _AddLocalFolderDialog(localLibrary: localLibrary),
);

final class _AddLocalFolderDialog extends StatefulWidget {
  const _AddLocalFolderDialog({required this.localLibrary});

  final LocalLibraryController localLibrary;

  @override
  State<_AddLocalFolderDialog> createState() => _AddLocalFolderDialogState();
}

final class _AddLocalFolderDialogState extends State<_AddLocalFolderDialog> {
  final _controller = TextEditingController();
  final _focus = FocusNode();
  bool _submitting = false;
  bool _browsing = false;
  bool _invalid = false;
  late final List<LocalFolder> _suggestions = _buildSuggestions();

  List<LocalFolder> _buildSuggestions() {
    final existing = {
      for (final folder in widget.localLibrary.folders) folder.path,
    };
    return [
      for (final folder in defaultSuggestedFolders())
        if (!existing.contains(folder.path)) folder,
    ];
  }

  Future<void> _addPath(String path) async {
    if (_submitting) return;
    setState(() {
      _submitting = true;
      _invalid = false;
    });
    final added = await widget.localLibrary.addFolder(path);
    if (!mounted) return;
    if (added) {
      Navigator.of(context).pop();
    } else {
      setState(() {
        _submitting = false;
        _invalid = true;
      });
    }
  }

  Future<void> _browseNative() async {
    if (_browsing || _submitting || !Platform.isLinux) return;
    setState(() => _browsing = true);
    try {
      final picked = await _pickLinuxDirectory();
      if (!mounted || picked == null) return;
      _controller.text = picked;
      _controller.selection = TextSelection.collapsed(offset: picked.length);
      setState(() => _invalid = false);
      _focus.requestFocus();
    } finally {
      if (mounted) setState(() => _browsing = false);
    }
  }

  static Future<String?> _pickLinuxDirectory() async {
    for (final (cmd, args) in const [
      ('zenity', ['--file-selection', '--directory']),
      ('kdialog', ['--getexistingdirectory']),
    ]) {
      try {
        final result = await Process.run(cmd, args);
        if (result.exitCode == 0) {
          final path = (result.stdout as String).trim();
          if (path.isNotEmpty) return path;
        }
        return null;
      } on ProcessException {
        // Picker tool not installed; try next or let the user type a path.
      }
    }
    return null;
  }

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Dialog(
      backgroundColor: SonePalette.surface,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(SoneRadius.panel)),
      ),
      insetPadding: const EdgeInsets.all(SoneSpace.lg),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 500),
        child: Padding(
          padding: const EdgeInsets.all(SoneSpace.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: SoneSpace.md,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text(l10n.addFolder, style: SoneType.sectionTitle),
                    ),
                  ),
                  SoneIconButton(
                    icon: Icons.close_rounded,
                    tooltip: l10n.close,
                    onPressed: _submitting
                        ? null
                        : () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: SoneSpace.sm,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _controller,
                      focusNode: _focus,
                      autofocus: true,
                      enabled: !_submitting,
                      textInputAction: TextInputAction.done,
                      onChanged: (_) {
                        if (_invalid) setState(() => _invalid = false);
                      },
                      onSubmitted: (value) {
                        if (value.trim().isNotEmpty) {
                          unawaited(_addPath(value));
                        }
                      },
                      decoration: InputDecoration(
                        labelText: l10n.folderPath,
                        contentPadding: const EdgeInsets.all(SoneSpace.md),
                        errorText: _invalid ? l10n.folderNotFound : null,
                      ),
                    ),
                  ),
                  if (Platform.isLinux)
                    Padding(
                      padding: const EdgeInsets.only(top: SoneSpace.xs),
                      child: TextButton(
                        onPressed: _browsing || _submitting
                            ? null
                            : _browseNative,
                        child: Text(l10n.browse),
                      ),
                    ),
                ],
              ),
              if (_suggestions.isNotEmpty) ...[
                Text(l10n.suggestedFolders, style: SoneType.eyebrow),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 210),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: _suggestions.length,
                    itemBuilder: (context, index) {
                      final folder = _suggestions[index];
                      return ListTile(
                        shape: const RoundedRectangleBorder(
                          borderRadius: BorderRadius.all(
                            Radius.circular(SoneRadius.control),
                          ),
                        ),
                        leading: const Icon(Icons.folder_outlined),
                        title: Text(
                          folder.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          folder.path,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: SoneType.caption,
                        ),
                        onTap: _submitting
                            ? null
                            : () => unawaited(_addPath(folder.path)),
                      );
                    },
                  ),
                ),
              ],
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: ValueListenableBuilder<TextEditingValue>(
                  valueListenable: _controller,
                  builder: (context, value, _) => FilledButton(
                    onPressed: _submitting || value.text.trim().isEmpty
                        ? null
                        : () => unawaited(_addPath(value.text)),
                    child: Text(l10n.addAction),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

final class LocalSyncNotice extends StatelessWidget {
  const LocalSyncNotice({required this.localLibrary, super.key});

  final LocalLibraryController localLibrary;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: localLibrary,
    builder: (context, _) {
      final scanning = localLibrary.scanning;
      final error = localLibrary.error;
      if (!scanning && error == null) return const SizedBox.shrink();
      final l10n = AppLocalizations.of(context);
      return Padding(
        padding: const EdgeInsets.only(top: SoneSpace.sm),
        child: SoneSurface(
          color: SonePalette.elevated,
          radius: SoneRadius.control,
          child: Padding(
            padding: const EdgeInsets.all(SoneSpace.md),
            child: Row(
              spacing: SoneSpace.sm,
              children: [
                if (scanning)
                  const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else
                  const Icon(Icons.error_outline_rounded, size: 18),
                Expanded(
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      scanning ? l10n.scanningFolders : error!,
                      style: SoneType.metadata,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}
