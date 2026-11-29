import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import '../local/local_library.dart';
import '../session/session.dart';
import 'components.dart';
import 'connection_view.dart';
import 'design.dart';
import 'local_sources_view.dart';
import 'model.dart';

const soneAppVersion = '1.0.0';

final class SettingsView extends StatelessWidget {
  const SettingsView({
    required this.model,
    required this.compact,
    this.localLibrary,
    this.session,
    super.key,
  });

  final ShellController model;
  final bool compact;
  final LocalLibraryController? localLibrary;
  final MusicSession? session;

  @override
  Widget build(BuildContext context) {
    final listenables = <Listenable>[
      model,
      model.localeOverride,
      ?localLibrary,
      ?session,
    ];
    return ListenableBuilder(
      listenable: Listenable.merge(listenables),
      builder: (context, _) => _buildContent(context),
    );
  }

  Widget _buildContent(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final pad = compact ? SoneSpace.lg : SoneSpace.xl;
    final local = localLibrary;
    final tg = session;
    final telegramReady = tg != null && tg.stage == SessionStage.ready;
    final selectedChat = tg?.selectedChat;
    final localeCode = model.localeOverride.value?.languageCode;

    final bottomPad = pad + (compact && model.current != null ? 92.0 : 0.0);

    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(pad, pad, pad, bottomPad),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: SoneSpace.lg,
          children: [
            Semantics(
              header: true,
              child: Text(
                l10n.settings,
                style: compact
                    ? SoneType.headline.copyWith(fontSize: 25)
                    : SoneType.headline,
              ),
            ),
            if (local != null)
              _SettingsSection(
                title: l10n.localFoldersSection,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: SoneSpace.sm,
                  children: [
                    if (local.folders.isEmpty)
                      Text(l10n.noLocalFolders, style: SoneType.metadata)
                    else
                      for (final folder in local.folders)
                        Row(
                          spacing: SoneSpace.sm,
                          children: [
                            const Icon(
                              Icons.folder_outlined,
                              size: 18,
                              color: SonePalette.muted,
                            ),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    folder.label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: SoneType.title,
                                  ),
                                  Text(
                                    folder.path,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: SoneType.caption,
                                  ),
                                ],
                              ),
                            ),
                            SoneIconButton(
                              icon: Icons.delete_outline_rounded,
                              tooltip: l10n.removeFolder,
                              size: 36,
                              iconSize: 18,
                              onPressed: () =>
                                  unawaited(local.removeFolder(folder.path)),
                            ),
                          ],
                        ),
                    const SizedBox(height: SoneSpace.xs),
                    Wrap(
                      spacing: SoneSpace.sm,
                      runSpacing: SoneSpace.xs,
                      children: [
                        TextButton.icon(
                          onPressed: () =>
                              showAddLocalFolderDialog(context, local),
                          icon: const Icon(
                            Icons.create_new_folder_outlined,
                            size: 18,
                          ),
                          label: Text(l10n.addFolder),
                        ),
                        if (local.folders.isNotEmpty)
                          TextButton.icon(
                            onPressed: local.scanning ? null : local.rescan,
                            icon: const Icon(Icons.refresh_rounded, size: 18),
                            label: Text(l10n.rescanFolders),
                          ),
                      ],
                    ),
                    LocalSyncNotice(localLibrary: local),
                  ],
                ),
              ),
            if (local != null)
              _SettingsSection(
                title: l10n.artworkSection,
                child: Row(
                  spacing: SoneSpace.md,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: SoneSpace.xs,
                        children: [
                          Text(l10n.fetchMissingArtwork, style: SoneType.body),
                          Text(
                            l10n.fetchMissingArtworkHint,
                            style: SoneType.caption,
                          ),
                        ],
                      ),
                    ),
                    Switch(
                      value: local.remoteArtworkEnabled,
                      onChanged: (value) =>
                          unawaited(local.setRemoteArtworkEnabled(value)),
                    ),
                  ],
                ),
              ),
            if (tg != null)
              _SettingsSection(
                title: l10n.telegramSection,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: SoneSpace.sm,
                  children: [
                    Text(
                      telegramReady
                          ? (selectedChat == null
                                ? l10n.telegramConnected
                                : '${l10n.telegramConnected} · ${selectedChat.isSavedMessages ? l10n.savedMessages : selectedChat.title}')
                          : l10n.telegramNotConnected,
                      style: SoneType.metadata,
                    ),
                    Wrap(
                      spacing: SoneSpace.sm,
                      runSpacing: SoneSpace.xs,
                      children: [
                        if (telegramReady) ...[
                          TextButton.icon(
                            onPressed: () => showTelegramSources(context, tg),
                            icon: const Icon(Icons.forum_outlined, size: 18),
                            label: Text(l10n.chooseTelegramChat),
                          ),
                          if (selectedChat != null)
                            TextButton.icon(
                              onPressed: tg.syncing ? null : tg.sync,
                              icon: const Icon(Icons.sync_rounded, size: 18),
                              label: Text(l10n.syncLibrary),
                            ),
                        ] else
                          TextButton.icon(
                            onPressed: () =>
                                showTelegramConnectDialog(context, tg),
                            icon: const Icon(
                              Icons.chat_bubble_outline_rounded,
                              size: 18,
                            ),
                            label: Text(l10n.connectTelegram),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            _SettingsSection(
              title: l10n.languageSection,
              child: Wrap(
                spacing: SoneSpace.sm,
                runSpacing: SoneSpace.xs,
                children: [
                  SoneFilterButton(
                    label: l10n.languageSystem,
                    selected: localeCode == null,
                    compact: compact,
                    onPressed: () => model.setLocaleOverride(null),
                  ),
                  SoneFilterButton(
                    label: l10n.languageRussian,
                    selected: localeCode == 'ru',
                    compact: compact,
                    onPressed: () =>
                        model.setLocaleOverride(const Locale('ru')),
                  ),
                  SoneFilterButton(
                    label: l10n.languageEnglish,
                    selected: localeCode == 'en',
                    compact: compact,
                    onPressed: () =>
                        model.setLocaleOverride(const Locale('en')),
                  ),
                ],
              ),
            ),
            _SettingsSection(
              title: l10n.aboutApp,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: SoneSpace.sm,
                children: [
                  const Text('Sone', style: SoneType.wordmark),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(l10n.appVersion, style: SoneType.metadata),
                      const Text(soneAppVersion, style: SoneType.title),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

final class _SettingsSection extends StatelessWidget {
  const _SettingsSection({required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return SoneSurface(
      color: SonePalette.elevated,
      radius: SoneRadius.control,
      child: Padding(
        padding: const EdgeInsets.all(SoneSpace.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: SoneSpace.md,
          children: [
            Text(title, style: SoneType.sectionTitle),
            child,
          ],
        ),
      ),
    );
  }
}
