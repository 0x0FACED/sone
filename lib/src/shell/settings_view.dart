import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import '../local/local_library.dart';
import '../session/session.dart';
import '../update/github_release.dart';
import '../update/update_controller.dart';
import 'components.dart';
import 'connection_view.dart';
import 'design.dart';
import 'local_sources_view.dart';
import 'model.dart';

final class SettingsView extends StatefulWidget {
  const SettingsView({
    required this.model,
    required this.compact,
    this.localLibrary,
    this.session,
    this.updates,
    super.key,
  });

  final ShellController model;
  final bool compact;
  final LocalLibraryController? localLibrary;
  final MusicSession? session;
  final UpdateController? updates;

  @override
  State<SettingsView> createState() => _SettingsViewState();
}

final class _SettingsViewState extends State<SettingsView> {
  @override
  void initState() {
    super.initState();
    _checkAfterFrame();
  }

  @override
  void didUpdateWidget(SettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.updates != oldWidget.updates) _checkAfterFrame();
  }

  void _checkAfterFrame() {
    if (widget.updates == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final updates = widget.updates;
      if (updates != null) unawaited(updates.checkOnFirstVisible());
    });
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    final listenables = <Listenable>[
      model,
      model.localeOverride,
      model.ambientArtwork,
      ?widget.localLibrary,
      ?widget.session,
    ];
    return ListenableBuilder(
      listenable: Listenable.merge(listenables),
      builder: (context, _) => _buildContent(context),
    );
  }

  Widget _buildContent(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final model = widget.model;
    final compact = widget.compact;
    final pad = compact ? SoneSpace.lg : SoneSpace.xl;
    final local = widget.localLibrary;
    final tg = widget.session;
    final telegramReady = tg != null && tg.stage == SessionStage.ready;
    final telegramSigningOut = tg?.stage == SessionStage.signingOut;
    final telegramSignOutFailed =
        tg?.stage == SessionStage.failed &&
        tg?.problem == SessionProblem.signOut;
    final selectedChat = tg?.selectedChat;
    final localeCode = model.localeOverride.value?.languageCode;

    final bottomPad = pad + (compact && model.miniPlayerVisible ? 92.0 : 0.0);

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
            _SettingsSection(
              title: l10n.artworkSection,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: SoneSpace.md,
                children: [
                  if (local != null) ...[
                    Row(
                      spacing: SoneSpace.md,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            spacing: SoneSpace.xs,
                            children: [
                              Text(
                                l10n.fetchMissingArtwork,
                                style: SoneType.body,
                              ),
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
                    const Divider(color: SonePalette.border, height: 1),
                  ],
                  Row(
                    spacing: SoneSpace.md,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: SoneSpace.xs,
                          children: [
                            Text(l10n.ambientArtwork, style: SoneType.body),
                            Text(
                              l10n.ambientArtworkHint,
                              style: SoneType.caption,
                            ),
                          ],
                        ),
                      ),
                      Switch(
                        key: const ValueKey('ambient-artwork-switch'),
                        value: model.ambientArtwork.value.enabled,
                        onChanged: (value) =>
                            model.setAmbientArtwork(enabled: value),
                      ),
                    ],
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _AmbientCheckRow(
                        checkboxKey: const ValueKey('ambient-check-main'),
                        label: l10n.ambientArtworkMain,
                        value: model.ambientArtwork.value.onMain,
                        enabled: model.ambientArtwork.value.enabled,
                        onChanged: (value) =>
                            model.setAmbientArtwork(onMain: value),
                      ),
                      _AmbientCheckRow(
                        checkboxKey: const ValueKey('ambient-check-mini'),
                        label: l10n.ambientArtworkMiniPlayer,
                        value: model.ambientArtwork.value.inMiniPlayer,
                        enabled: model.ambientArtwork.value.enabled,
                        onChanged: (value) =>
                            model.setAmbientArtwork(inMiniPlayer: value),
                      ),
                      _AmbientCheckRow(
                        checkboxKey: const ValueKey('ambient-check-player'),
                        label: l10n.ambientArtworkPlayer,
                        value: model.ambientArtwork.value.inPlayer,
                        enabled: model.ambientArtwork.value.enabled,
                        onChanged: (value) =>
                            model.setAmbientArtwork(inPlayer: value),
                      ),
                    ],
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
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        switch (tg.stage) {
                          SessionStage.ready when selectedChat != null =>
                            '${l10n.telegramConnected} · ${selectedChat.isSavedMessages ? l10n.savedMessages : selectedChat.title}',
                          SessionStage.ready => l10n.telegramConnected,
                          SessionStage.signingOut => l10n.telegramSigningOut,
                          SessionStage.failed when telegramSignOutFailed =>
                            l10n.telegramSignOutFailed,
                          _ => l10n.telegramNotConnected,
                        },
                        style: telegramSignOutFailed
                            ? SoneType.metadata.copyWith(
                                color: Theme.of(context).colorScheme.error,
                              )
                            : SoneType.metadata,
                      ),
                    ),
                    if (tg.errorCode case final code?
                        when telegramSignOutFailed)
                      Text(
                        l10n.telegramErrorCode(code),
                        style: SoneType.caption,
                      ),
                    if (!telegramSigningOut && !telegramSignOutFailed)
                      Text(
                        telegramReady
                            ? '${l10n.telegramApiCredentialsReuse} ${l10n.telegramApiCredentialsRequireSignOut}'
                            : l10n.telegramApiCredentialsReuse,
                        style: SoneType.caption,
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
                        ],
                        if (telegramReady || telegramSigningOut)
                          TextButton.icon(
                            onPressed: telegramSigningOut
                                ? null
                                : () => _confirmTelegramSignOut(context, tg),
                            icon: const Icon(Icons.logout_rounded, size: 18),
                            label: Text(l10n.telegramSignOut),
                          )
                        else ...[
                          TextButton.icon(
                            onPressed: () =>
                                showTelegramConnectDialog(context, tg),
                            icon: const Icon(
                              Icons.chat_bubble_outline_rounded,
                              size: 18,
                            ),
                            label: Text(
                              telegramSignOutFailed
                                  ? l10n.telegramReconnect
                                  : l10n.connectTelegram,
                            ),
                          ),
                          if (!telegramSignOutFailed)
                            TextButton.icon(
                              onPressed: () => showTelegramConnectDialog(
                                context,
                                tg,
                                replaceCredentials: true,
                              ),
                              icon: const Icon(Icons.key_outlined, size: 18),
                              label: Text(l10n.changeApiCredentials),
                            ),
                        ],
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
              child: _AboutUpdate(updates: widget.updates),
            ),
          ],
        ),
      ),
    );
  }
}

final class _AboutUpdate extends StatelessWidget {
  const _AboutUpdate({required this.updates});

  final UpdateController? updates;

  @override
  Widget build(BuildContext context) {
    final updates = this.updates;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: SoneSpace.sm,
      children: [
        const Text('Sone', style: SoneType.wordmark),
        if (updates != null)
          ListenableBuilder(
            listenable: updates,
            builder: (context, _) => _buildUpdate(context, updates),
          )
        else
          _versionRow(context, null),
      ],
    );
  }

  Widget _versionRow(BuildContext context, String? installed) {
    final l10n = AppLocalizations.of(context);
    return Row(
      children: [
        Expanded(child: Text(l10n.appVersion, style: SoneType.metadata)),
        Flexible(
          child: Text(
            installed ?? l10n.updateVersionUnavailable,
            style: SoneType.title,
            textAlign: TextAlign.end,
          ),
        ),
      ],
    );
  }

  Widget _buildUpdate(BuildContext context, UpdateController updates) {
    final l10n = AppLocalizations.of(context);
    final status = updates.status;
    final release = updates.release;
    final problem = updates.problem;
    final message = switch (status) {
      UpdateStatus.idle || UpdateStatus.checkFailed => null,
      UpdateStatus.checking => l10n.updateChecking,
      UpdateStatus.noRelease => l10n.updateNoRelease,
      UpdateStatus.upToDate => l10n.updateCurrent,
      UpdateStatus.available => l10n.updateAvailable(
        release!.version.toString(),
      ),
      UpdateStatus.downloading => l10n.updateDownloading,
      UpdateStatus.ready => l10n.updateReady,
      UpdateStatus.installing => l10n.updateOpeningInstaller,
    };
    final error = switch (problem) {
      null => null,
      UpdateProblem.installedVersion => l10n.updateVersionError,
      UpdateProblem.network => l10n.updateNetworkError,
      UpdateProblem.rateLimited => l10n.updateRateLimited,
      UpdateProblem.invalidRelease => l10n.updateInvalidRelease,
      UpdateProblem.releasePage => l10n.updateReleasePageError,
      UpdateProblem.download => l10n.updateDownloadError,
      UpdateProblem.integrity => l10n.updateIntegrityError,
      UpdateProblem.installPermission => l10n.updateInstallerPermission,
      UpdateProblem.signature => l10n.updateSignerError,
      UpdateProblem.invalidApk => l10n.updateApkError,
      UpdateProblem.installer => l10n.updateInstallerError,
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: SoneSpace.sm,
      children: [
        _versionRow(context, updates.installedVersion),
        if (message != null) Semantics(liveRegion: true, child: Text(message)),
        if (error != null)
          Semantics(
            liveRegion: true,
            child: Text(
              error,
              style: problem == UpdateProblem.installPermission
                  ? SoneType.metadata
                  : TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        if (status == UpdateStatus.checking ||
            status == UpdateStatus.downloading ||
            status == UpdateStatus.installing)
          LinearProgressIndicator(
            value: status == UpdateStatus.downloading ? updates.progress : null,
            semanticsLabel: message,
          ),
        if (status == UpdateStatus.available)
          if (!updates.supportsAndroidInstall)
            Text(l10n.updatePortableHint, style: SoneType.metadata)
          else if (release?.androidApk == null)
            Text(l10n.updateNoVerifiedApk, style: SoneType.metadata),
        Wrap(
          spacing: SoneSpace.sm,
          runSpacing: SoneSpace.xs,
          children: [
            if (status == UpdateStatus.available &&
                updates.supportsAndroidInstall &&
                release?.androidApk != null)
              FilledButton.icon(
                onPressed: updates.download,
                icon: const Icon(Icons.download_outlined, size: 18),
                label: Text(l10n.updateDownload),
              ),
            if (status == UpdateStatus.ready)
              FilledButton.icon(
                onPressed: updates.install,
                icon: const Icon(Icons.install_mobile_outlined, size: 18),
                label: Text(l10n.updateInstall),
              ),
            if (release != null && !updates.busy)
              OutlinedButton.icon(
                onPressed: updates.openRelease,
                icon: const Icon(Icons.open_in_new, size: 18),
                label: Text(l10n.updateOpenRelease),
              ),
            TextButton.icon(
              onPressed: updates.busy ? null : updates.check,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: Text(
                status == UpdateStatus.checkFailed
                    ? l10n.updateRetry
                    : l10n.updateCheck,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

Future<void> _confirmTelegramSignOut(
  BuildContext context,
  MusicSession session,
) async {
  if (session.stage != SessionStage.ready) return;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) {
      final l10n = AppLocalizations.of(context);
      final colors = Theme.of(context).colorScheme;
      return AlertDialog(
        backgroundColor: SonePalette.surface,
        scrollable: true,
        title: Text(l10n.telegramSignOutTitle, style: SoneType.sectionTitle),
        content: Text(l10n.telegramSignOutWarning, style: SoneType.body),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(l10n.cancelAction),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: colors.error,
              foregroundColor: colors.onError,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(l10n.telegramSignOut),
          ),
        ],
      );
    },
  );
  if (confirmed == true && session.stage == SessionStage.ready) {
    await session.signOut();
  }
}

final class _AmbientCheckRow extends StatelessWidget {
  const _AmbientCheckRow({
    required this.checkboxKey,
    required this.label,
    required this.value,
    required this.enabled,
    required this.onChanged,
  });

  final Key checkboxKey;
  final String label;
  final bool value;
  final bool enabled;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(SoneRadius.control),
      onTap: enabled ? () => onChanged(!value) : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: SoneSpace.xs),
        child: Row(
          spacing: SoneSpace.sm,
          children: [
            Checkbox(
              key: checkboxKey,
              value: value,
              visualDensity: VisualDensity.compact,
              onChanged: enabled ? (next) => onChanged(next ?? false) : null,
            ),
            Expanded(
              child: Text(
                label,
                style: SoneType.body.copyWith(
                  color: enabled ? SonePalette.foreground : SonePalette.dim,
                ),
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
