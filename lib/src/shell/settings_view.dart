import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import '../library.dart';
import '../local/local_library.dart';
import '../network_proxy.dart';
import '../session/session.dart';
import '../update/github_release.dart';
import '../update/update_controller.dart';
import 'components.dart';
import 'connection_view.dart';
import 'design.dart';
import 'equalizer_sheet.dart';
import 'hidden_files_sheet.dart';
import 'lan_sync_section.dart';
import 'local_sources_view.dart';
import 'model.dart';
import 'proxy_dialog.dart';
import 'transfer_dialog.dart';

final class SettingsView extends StatefulWidget {
  const SettingsView({
    required this.model,
    required this.compact,
    this.localLibrary,
    this.session,
    this.updates,
    this.proxyChecker = const SocketNetworkProxyChecker(),
    super.key,
  });

  final ShellController model;
  final bool compact;
  final LocalLibraryController? localLibrary;
  final MusicSession? session;
  final UpdateController? updates;
  final NetworkProxyChecker proxyChecker;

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
      model.accent,
      model.crossfade,
      model.equalizer,
      model.networkProxy,
      ?model.linuxWindow,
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
    final transferSupported =
        defaultTargetPlatform == TargetPlatform.linux ||
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.android;
    final tg = widget.session;
    final telegramReady = tg != null && tg.stage == SessionStage.ready;
    final telegramSigningOut = tg?.stage == SessionStage.signingOut;
    final telegramSignOutFailed =
        tg?.stage == SessionStage.failed &&
        tg?.problem == SessionProblem.signOut;
    final selectedChat = tg?.selectedChat;
    final localeCode = model.localeOverride.value?.languageCode;
    final ambient = model.ambientArtwork.value;
    final accentPrefs = model.accent.value;
    final crossfadePrefs = model.crossfade.value;
    final eqPrefs = model.equalizer.value;
    final proxyPrefs = model.networkProxy.value;

    final bottomPad = pad + (compact && model.miniPlayerVisible ? 92.0 : 0.0);

    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(pad, pad, pad, bottomPad),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 660),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: SoneSpace.xl,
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
              _SettingsGroup(
                title: l10n.localFoldersSection,
                children: [
                  if (local.folders.isEmpty)
                    _SettingRow(
                      icon: Icons.folder_off_outlined,
                      title: l10n.noLocalFolders,
                      mutedTitle: true,
                    )
                  else
                    for (final folder in local.folders)
                      _SettingRow(
                        icon: local.isTransferredFolder(folder.path)
                            ? Icons.phonelink_setup_rounded
                            : Icons.folder_outlined,
                        title: local.isTransferredFolder(folder.path)
                            ? l10n.transferredMusic
                            : folder.label,
                        subtitle: folder.path,
                        subtitleMaxLines: 1,
                        trailing: local.isTransferredFolder(folder.path)
                            ? null
                            : SoneIconButton(
                                icon: Icons.delete_outline_rounded,
                                tooltip: l10n.removeFolder,
                                size: 36,
                                iconSize: 18,
                                onPressed: () =>
                                    unawaited(local.removeFolder(folder.path)),
                              ),
                      ),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: SoneSpace.lg,
                      vertical: SoneSpace.md,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: _ActionChipButton(
                            icon: Icons.create_new_folder_outlined,
                            label: l10n.addFolder,
                            onPressed: () =>
                                showAddLocalFolderDialog(context, local),
                          ),
                        ),
                        if (local.folders.isNotEmpty) ...[
                          const SizedBox(width: SoneSpace.sm),
                          Expanded(
                            child: _ActionChipButton(
                              icon: Icons.refresh_rounded,
                              label: local.scanning
                                  ? l10n.scanningFolders
                                  : l10n.rescanFolders,
                              spinning: local.scanning,
                              onPressed: local.scanning ? null : local.rescan,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (local.error != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        SoneSpace.lg,
                        0,
                        SoneSpace.lg,
                        SoneSpace.md,
                      ),
                      child: LocalScanError(localLibrary: local),
                    ),
                  _NavigationRow(
                    key: const ValueKey('settings-hidden-files'),
                    icon: Icons.cleaning_services_outlined,
                    title: l10n.hiddenFilesTitle,
                    subtitle: local.hiddenLocalFilesCount > 0
                        ? l10n.hiddenFilesRowCount(local.hiddenLocalFilesCount)
                        : l10n.hiddenFilesRowSubtitle,
                    onTap: () =>
                        unawaited(showHiddenFilesSheet(context, local)),
                  ),
                ],
              ),
            if (local != null && !model.demo && transferSupported)
              _SettingsGroup(
                title: l10n.transferSection,
                children: [
                  _NavigationRow(
                    key: const ValueKey('settings-sync-and-transfer'),
                    icon: Icons.sync_rounded,
                    accentIcon: true,
                    title: l10n.syncAndTransferTitle,
                    subtitle: l10n.syncAndTransferSubtitle,
                    onTap: () =>
                        unawaited(_showSyncAndTransferSheet(context, model)),
                  ),
                ],
              ),
            _SettingsGroup(
              title: l10n.playbackSection,
              children: [
                _SwitchRow(
                  icon: Icons.waves_rounded,
                  title: l10n.crossfadeTitle,
                  subtitle: l10n.crossfadeHint,
                  switchKey: const ValueKey('crossfade-switch'),
                  value: crossfadePrefs.enabled,
                  onChanged: (value) => model.setCrossfade(enabled: value),
                ),
                _CrossfadeDurationPanel(
                  enabled: crossfadePrefs.enabled,
                  seconds: crossfadePrefs.clampedDurationSeconds,
                  onChanged: (seconds) =>
                      model.setCrossfade(durationSeconds: seconds),
                ),
                if (model.duckingVolumePercent case final percent?)
                  _DuckingVolumePanel(
                    percent: percent,
                    onChanged: (value) =>
                        model.setDuckingVolumePercent(value, persist: false),
                    onChangeEnd: model.setDuckingVolumePercent,
                  ),
                _NavigationRow(
                  key: const ValueKey('settings-eq-row'),
                  icon: Icons.equalizer_rounded,
                  accentIcon: eqPrefs.enabled,
                  title: l10n.equalizerTitle,
                  subtitle: equalizerStatusLabel(l10n, eqPrefs),
                  onTap: () => unawaited(showEqualizerSheet(context, model)),
                ),
                if (local != null)
                  _SwitchRow(
                    icon: Icons.lyrics_outlined,
                    title: l10n.lyricsFetchTitle,
                    subtitle: l10n.lyricsFetchHint,
                    switchKey: const ValueKey('remote-lyrics-switch'),
                    value: local.remoteLyricsEnabled,
                    onChanged: (value) =>
                        unawaited(local.setRemoteLyricsEnabled(value)),
                  ),
              ],
            ),
            _SettingsGroup(
              title: l10n.appearanceSection,
              children: [
                _AccentPresetRow(
                  selected: accentPrefs.preset,
                  onSelect: (preset) => model.setAccent(preset: preset),
                ),
                _SwitchRow(
                  icon: Icons.auto_awesome_outlined,
                  title: l10n.accentFromArtwork,
                  subtitle: l10n.accentFromArtworkHint,
                  switchKey: const ValueKey('accent-from-artwork-switch'),
                  value: accentPrefs.followArtwork,
                  onChanged: (value) => model.setAccent(followArtwork: value),
                ),
                if (model.linuxWindow case final window?)
                  _SwitchRow(
                    icon: Icons.web_asset_outlined,
                    title: l10n.hideTitleBar,
                    subtitle: window.showRestartHint
                        ? l10n.titleBarRestartHint
                        : l10n.hideTitleBarHint,
                    switchKey: const ValueKey('hide-title-bar-switch'),
                    value: window.titleBarHidden,
                    onChanged: (hidden) =>
                        unawaited(window.setTitleBarHidden(hidden)),
                  ),
              ],
            ),
            _SettingsGroup(
              title: l10n.artworkSection,
              children: [
                if (local != null)
                  _SwitchRow(
                    icon: Icons.image_search_outlined,
                    title: l10n.fetchMissingArtwork,
                    subtitle: l10n.fetchMissingArtworkHint,
                    value: local.remoteArtworkEnabled,
                    onChanged: (value) =>
                        unawaited(local.setRemoteArtworkEnabled(value)),
                  ),
                _SwitchRow(
                  icon: Icons.blur_on_rounded,
                  title: l10n.ambientArtwork,
                  subtitle: l10n.ambientArtworkHint,
                  switchKey: const ValueKey('ambient-artwork-switch'),
                  value: ambient.enabled,
                  onChanged: (value) => model.setAmbientArtwork(enabled: value),
                ),
                _AmbientTargetsPanel(
                  enabled: ambient.enabled,
                  children: [
                    _AmbientCheckRow(
                      checkboxKey: const ValueKey('ambient-check-main'),
                      label: l10n.ambientArtworkMain,
                      value: ambient.onMain,
                      enabled: ambient.enabled,
                      onChanged: (value) =>
                          model.setAmbientArtwork(onMain: value),
                    ),
                    _AmbientCheckRow(
                      checkboxKey: const ValueKey('ambient-check-mini'),
                      label: l10n.ambientArtworkMiniPlayer,
                      value: ambient.inMiniPlayer,
                      enabled: ambient.enabled,
                      onChanged: (value) =>
                          model.setAmbientArtwork(inMiniPlayer: value),
                    ),
                    _AmbientCheckRow(
                      checkboxKey: const ValueKey('ambient-check-player'),
                      label: l10n.ambientArtworkPlayer,
                      value: ambient.inPlayer,
                      enabled: ambient.enabled,
                      onChanged: (value) =>
                          model.setAmbientArtwork(inPlayer: value),
                    ),
                  ],
                ),
              ],
            ),
            if (tg != null)
              _SettingsGroup(
                title: l10n.telegramSection,
                children: [
                  _TelegramStatusRow(
                    tg: tg,
                    telegramReady: telegramReady,
                    telegramSigningOut: telegramSigningOut,
                    telegramSignOutFailed: telegramSignOutFailed,
                    selectedChat: selectedChat,
                  ),
                  _ActionStrip(
                    children: [
                      if (telegramReady) ...[
                        _ActionChipButton(
                          icon: Icons.forum_outlined,
                          label: l10n.chooseTelegramChat,
                          accent: true,
                          onPressed: () => showTelegramSources(context, tg),
                        ),
                        if (selectedChat != null)
                          _ActionChipButton(
                            icon: Icons.sync_rounded,
                            label: l10n.syncLibrary,
                            spinning: tg.syncing,
                            onPressed: tg.syncing ? null : tg.sync,
                          ),
                      ],
                      if (telegramReady || telegramSigningOut)
                        _ActionChipButton(
                          icon: Icons.logout_rounded,
                          label: l10n.telegramSignOut,
                          destructive: true,
                          onPressed: telegramSigningOut
                              ? null
                              : () => _confirmTelegramSignOut(context, tg),
                        )
                      else ...[
                        _ActionChipButton(
                          icon: Icons.chat_bubble_outline_rounded,
                          label: telegramSignOutFailed
                              ? l10n.telegramReconnect
                              : l10n.connectTelegram,
                          accent: true,
                          onPressed: () =>
                              showTelegramConnectDialog(context, tg),
                        ),
                        if (!telegramSignOutFailed)
                          _ActionChipButton(
                            icon: Icons.key_outlined,
                            label: l10n.changeApiCredentials,
                            onPressed: () => showTelegramConnectDialog(
                              context,
                              tg,
                              replaceCredentials: true,
                            ),
                          ),
                      ],
                    ],
                  ),
                ],
              ),
            _SettingsGroup(
              title: l10n.networkSection,
              children: [
                _NavigationRow(
                  key: const ValueKey('settings-proxy-row'),
                  icon: Icons.hub_outlined,
                  accentIcon: proxyPrefs.enabled && proxyPrefs.isValid,
                  title: l10n.proxyTitle,
                  subtitle: proxySummaryLabel(l10n, proxyPrefs),
                  onTap: () => unawaited(
                    showProxySettingsSheet(
                      context,
                      model: model,
                      checker: widget.proxyChecker,
                    ),
                  ),
                ),
                if (proxyPrefs.isValid)
                  _SwitchRow(
                    icon: Icons.power_settings_new_rounded,
                    title: l10n.proxyEnableTitle,
                    subtitle: proxyPrefs.summaryLabel,
                    switchKey: const ValueKey('settings-proxy-switch'),
                    value: proxyPrefs.enabled,
                    onChanged: (value) => model.setNetworkProxy(
                      proxyPrefs.copyWith(enabled: value),
                    ),
                  ),
              ],
            ),
            _SettingsGroup(
              title: l10n.languageSection,
              children: [
                Padding(
                  padding: const EdgeInsets.all(SoneSpace.md),
                  child: _SegmentedLanguageControl(
                    compact: compact,
                    localeCode: localeCode,
                    onSelect: model.setLocaleOverride,
                  ),
                ),
              ],
            ),
            _SettingsGroup(
              title: l10n.aboutApp,
              children: [
                _AboutSectionBody(updates: widget.updates, compact: compact),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

final class _SettingsGroup extends StatelessWidget {
  const _SettingsGroup({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final visible = <Widget>[];
    for (final child in children) {
      if (visible.isNotEmpty) {
        visible.add(const _HairlineDivider());
      }
      visible.add(child);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: SoneSpace.sm,
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.only(start: SoneSpace.xs),
          child: Text(
            title,
            style: SoneType.metadata.copyWith(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.25,
              color: SonePalette.muted,
            ),
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(SoneRadius.panel),
            border: Border.all(color: SonePalette.cardBorder),
          ),
          child: SoneSurface(
            radius: SoneRadius.panel,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: visible,
            ),
          ),
        ),
      ],
    );
  }
}

final class _HairlineDivider extends StatelessWidget {
  const _HairlineDivider();

  @override
  Widget build(BuildContext context) => Divider(
    height: 1,
    thickness: 1,
    color: SonePalette.border.withValues(alpha: 0.65),
  );
}

final class _LeadingIconBadge extends StatelessWidget {
  const _LeadingIconBadge({
    required this.icon,
    this.accent = false,
    this.dotColor,
  });

  final IconData icon;
  final bool accent;
  final Color? dotColor;

  @override
  Widget build(BuildContext context) {
    final palette = SonePalette.of(context);
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Container(
          width: 30,
          height: 30,
          decoration: accent
              ? BoxDecoration(
                  color: palette.accent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(SoneRadius.control),
                )
              : null,
          alignment: Alignment.center,
          child: Icon(
            icon,
            size: 20,
            color: accent ? palette.accent : SonePalette.muted,
          ),
        ),
        if (dotColor != null)
          Positioned(
            right: -1,
            top: -1,
            child: Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                color: dotColor,
                shape: BoxShape.circle,
                border: Border.all(color: SonePalette.surface, width: 1.5),
              ),
            ),
          ),
      ],
    );
  }
}

final class _SettingRow extends StatelessWidget {
  const _SettingRow({
    required this.icon,
    required this.title,
    this.subtitle,
    this.subtitleMaxLines = 3,
    this.trailing,
    this.mutedTitle = false,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final int subtitleMaxLines;
  final Widget? trailing;
  final bool mutedTitle;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: SoneSpace.lg,
        vertical: SoneSpace.md,
      ),
      child: Row(
        spacing: SoneSpace.md,
        children: [
          _LeadingIconBadge(icon: icon),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: mutedTitle
                      ? SoneType.metadata
                      : SoneType.body.copyWith(fontWeight: FontWeight.w600),
                ),
                if (subtitle != null && subtitle!.isNotEmpty)
                  Text(
                    subtitle!,
                    maxLines: subtitleMaxLines,
                    overflow: TextOverflow.ellipsis,
                    style: SoneType.caption,
                  ),
              ],
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

final class _NavigationRow extends StatefulWidget {
  const _NavigationRow({
    required this.icon,
    required this.title,
    required this.onTap,
    this.subtitle,
    this.accentIcon = false,
    super.key,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final VoidCallback onTap;
  final bool accentIcon;

  @override
  State<_NavigationRow> createState() => _NavigationRowState();
}

final class _NavigationRowState extends State<_NavigationRow> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    return SonePressScale(
      pressed: _pressed,
      scale: 0.992,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: widget.onTap,
          onHighlightChanged: (value) {
            if (_pressed != value && mounted) setState(() => _pressed = value);
          },
          hoverColor: SonePalette.hover,
          highlightColor: SonePalette.hover.withValues(alpha: 0.72),
          splashColor: SonePalette.of(context).accent.withValues(alpha: 0.14),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: SoneSpace.lg,
              vertical: SoneSpace.md,
            ),
            child: Row(
              spacing: SoneSpace.md,
              children: [
                _LeadingIconBadge(icon: widget.icon, accent: widget.accentIcon),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 2,
                    children: [
                      Text(
                        widget.title,
                        style: SoneType.body.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (widget.subtitle != null)
                        Text(widget.subtitle!, style: SoneType.caption),
                    ],
                  ),
                ),
                const Icon(
                  Icons.chevron_right_rounded,
                  size: 20,
                  color: SonePalette.muted,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

final class _SwitchRow extends StatelessWidget {
  const _SwitchRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
    this.switchKey,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;
  final Key? switchKey;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: SoneSpace.lg,
        vertical: SoneSpace.md,
      ),
      child: Row(
        spacing: SoneSpace.md,
        children: [
          _LeadingIconBadge(icon: icon, accent: value),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2,
              children: [
                Text(
                  title,
                  style: SoneType.body.copyWith(fontWeight: FontWeight.w600),
                ),
                Text(subtitle, style: SoneType.caption),
              ],
            ),
          ),
          Switch(key: switchKey, value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}

final class _AmbientTargetsPanel extends StatelessWidget {
  const _AmbientTargetsPanel({required this.enabled, required this.children});

  final bool enabled;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return AnimatedOpacity(
      opacity: enabled ? 1 : 0.65,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 160),
      child: Container(
        color: SonePalette.background.withValues(alpha: 0.35),
        padding: const EdgeInsets.fromLTRB(
          SoneSpace.lg + 34 + SoneSpace.md,
          SoneSpace.xs,
          SoneSpace.lg,
          SoneSpace.sm,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }
}

final class _CrossfadeDurationPanel extends StatelessWidget {
  const _CrossfadeDurationPanel({
    required this.enabled,
    required this.seconds,
    required this.onChanged,
  });

  final bool enabled;
  final int seconds;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final palette = SonePalette.of(context);
    final baseTheme = Theme.of(context).sliderTheme;
    return AnimatedOpacity(
      opacity: enabled ? 1 : 0.55,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 160),
      child: Container(
        color: SonePalette.background.withValues(alpha: 0.35),
        padding: const EdgeInsets.fromLTRB(
          SoneSpace.lg,
          SoneSpace.md,
          SoneSpace.lg,
          SoneSpace.md,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: SoneSpace.sm,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    l10n.crossfadeDuration,
                    style: SoneType.body.copyWith(
                      fontSize: 13.5,
                      color: enabled
                          ? SonePalette.foreground
                          : SonePalette.muted,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: SoneSpace.sm + 2,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: enabled
                        ? palette.accent.withValues(alpha: 0.14)
                        : SonePalette.elevated,
                    borderRadius: BorderRadius.circular(SoneRadius.control),
                    border: Border.all(
                      color: enabled
                          ? palette.accent.withValues(alpha: 0.35)
                          : SonePalette.border,
                    ),
                  ),
                  child: Text(
                    l10n.crossfadeSeconds(seconds),
                    key: const ValueKey('crossfade-duration-value'),
                    style: SoneType.title.copyWith(
                      fontSize: 13,
                      fontFeatures: tabularFigures,
                      color: enabled ? palette.accent : SonePalette.muted,
                    ),
                  ),
                ),
              ],
            ),
            SliderTheme(
              data: baseTheme.copyWith(
                trackHeight: 7,
                thumbShape: const RoundSliderThumbShape(
                  enabledThumbRadius: 9,
                  disabledThumbRadius: 8,
                ),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 18),
                tickMarkShape: const RoundSliderTickMarkShape(
                  tickMarkRadius: 2.5,
                ),
                activeTickMarkColor: palette.onAccent.withValues(alpha: 0.65),
                inactiveTickMarkColor: SonePalette.muted.withValues(
                  alpha: 0.45,
                ),
                disabledActiveTickMarkColor: SonePalette.muted.withValues(
                  alpha: 0.35,
                ),
                disabledInactiveTickMarkColor: SonePalette.muted.withValues(
                  alpha: 0.25,
                ),
                showValueIndicator: ShowValueIndicator.never,
              ),
              child: Slider(
                key: const ValueKey('crossfade-duration-slider'),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                value: seconds.toDouble(),
                min: CrossfadePrefs.minDurationSeconds.toDouble(),
                max: CrossfadePrefs.maxDurationSeconds.toDouble(),
                divisions:
                    CrossfadePrefs.maxDurationSeconds -
                    CrossfadePrefs.minDurationSeconds,
                label: l10n.crossfadeSeconds(seconds),
                onChanged: enabled ? (value) => onChanged(value.round()) : null,
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  for (
                    var s = CrossfadePrefs.minDurationSeconds;
                    s <= CrossfadePrefs.maxDurationSeconds;
                    s++
                  )
                    Flexible(
                      child: Text(
                        l10n.crossfadeSeconds(s),
                        textAlign: TextAlign.center,
                        style: SoneType.time.copyWith(
                          fontWeight: s == seconds
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: s == seconds && enabled
                              ? palette.accent
                              : SonePalette.dim,
                        ),
                      ),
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

final class _DuckingVolumePanel extends StatelessWidget {
  const _DuckingVolumePanel({
    required this.percent,
    required this.onChanged,
    required this.onChangeEnd,
  });

  final int percent;
  final ValueChanged<int> onChanged;
  final ValueChanged<int> onChangeEnd;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final title = l10n.duckingVolumeTitle;
    final hint = l10n.duckingVolumeHint;
    return MergeSemantics(
      child: Semantics(
        label: title,
        hint: hint,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: SoneSpace.lg,
            vertical: SoneSpace.md,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ExcludeSemantics(
                child: Row(
                  spacing: SoneSpace.sm,
                  children: [
                    Expanded(
                      child: Text(
                        title,
                        style: SoneType.body.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Text(
                      l10n.percent(percent),
                      style: SoneType.time.copyWith(
                        color: SonePalette.of(context).accent,
                      ),
                    ),
                  ],
                ),
              ),
              SliderTheme(
                data: SliderTheme.of(
                  context,
                ).copyWith(tickMarkShape: SliderTickMarkShape.noTickMark),
                child: Slider(
                  key: const ValueKey('ducking-volume-slider'),
                  value: percent.toDouble(),
                  max: 100,
                  divisions: 100,
                  semanticFormatterCallback: (value) =>
                      l10n.percent(value.round()),
                  onChanged: (value) => onChanged(value.round()),
                  onChangeEnd: (value) => onChangeEnd(value.round()),
                ),
              ),
              ExcludeSemantics(child: Text(hint, style: SoneType.caption)),
            ],
          ),
        ),
      ),
    );
  }
}

final class _ActionStrip extends StatelessWidget {
  const _ActionStrip({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: SoneSpace.lg,
        vertical: SoneSpace.md,
      ),
      child: Wrap(
        spacing: SoneSpace.sm,
        runSpacing: SoneSpace.xs,
        children: children,
      ),
    );
  }
}

final class _ActionChipButton extends StatefulWidget {
  const _ActionChipButton({
    required this.icon,
    required this.label,
    required this.onPressed,
    this.accent = false,
    this.destructive = false,
    this.spinning = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final bool accent;
  final bool destructive;
  final bool spinning;

  @override
  State<_ActionChipButton> createState() => _ActionChipButtonState();
}

final class _ActionChipButtonState extends State<_ActionChipButton> {
  final _states = WidgetStatesController();
  bool _pressed = false;

  @override
  void initState() {
    super.initState();
    _states.addListener(_onStatesChanged);
  }

  void _onStatesChanged() {
    final pressed = _states.value.contains(WidgetState.pressed);
    if (pressed != _pressed && mounted) setState(() => _pressed = pressed);
  }

  @override
  void dispose() {
    _states.removeListener(_onStatesChanged);
    _states.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final errorColor = Theme.of(context).colorScheme.error;
    final palette = SonePalette.of(context);
    final fg = widget.accent
        ? palette.onAccent
        : widget.destructive
        ? errorColor
        : SonePalette.foreground;
    final bg = widget.accent
        ? palette.accent
        : widget.destructive
        ? errorColor.withValues(alpha: 0.1)
        : SonePalette.elevated;
    final borderColor = widget.accent
        ? Colors.transparent
        : widget.destructive
        ? errorColor.withValues(alpha: 0.28)
        : SonePalette.border;

    final icon = Icon(widget.icon, size: 17);
    final displayIcon = widget.spinning ? SoneSpinningIcon(child: icon) : icon;

    final buttonTextStyle = Theme.of(
      context,
    ).textTheme.labelLarge?.merge(SoneType.title.copyWith(fontSize: 13));

    return SonePressScale(
      pressed: _pressed && widget.onPressed != null,
      scale: 0.965,
      child: TextButton.icon(
        onPressed: widget.onPressed,
        statesController: _states,
        icon: displayIcon,
        label: Text(widget.label, maxLines: 1, overflow: TextOverflow.ellipsis),
        style: TextButton.styleFrom(
          backgroundColor: bg,
          foregroundColor: fg,
          disabledForegroundColor: SonePalette.dim,
          disabledBackgroundColor: SonePalette.elevated.withValues(alpha: 0.5),
          minimumSize: const Size(0, 38),
          padding: const EdgeInsets.symmetric(
            horizontal: SoneSpace.md,
            vertical: SoneSpace.xs,
          ),
          textStyle: buttonTextStyle,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(SoneRadius.control),
            side: BorderSide(color: borderColor),
          ),
        ),
      ),
    );
  }
}

final class _TelegramStatusRow extends StatelessWidget {
  const _TelegramStatusRow({
    required this.tg,
    required this.telegramReady,
    required this.telegramSigningOut,
    required this.telegramSignOutFailed,
    required this.selectedChat,
  });

  final MusicSession tg;
  final bool telegramReady;
  final bool telegramSigningOut;
  final bool telegramSignOutFailed;
  final SourceChat? selectedChat;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final errorColor = Theme.of(context).colorScheme.error;
    final statusColor = telegramSignOutFailed
        ? errorColor
        : telegramReady
        ? SonePalette.of(context).accent
        : SonePalette.dim;

    final chat = selectedChat;
    final statusText = switch (tg.stage) {
      SessionStage.ready when chat != null =>
        '${l10n.telegramConnected} · ${chat.isSavedMessages ? l10n.savedMessages : chat.title}',
      SessionStage.ready => l10n.telegramConnected,
      SessionStage.signingOut => l10n.telegramSigningOut,
      SessionStage.failed when telegramSignOutFailed =>
        l10n.telegramSignOutFailed,
      _ => l10n.telegramNotConnected,
    };

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: SoneSpace.lg,
        vertical: SoneSpace.md,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: SoneSpace.md,
        children: [
          _LeadingIconBadge(
            icon: Icons.send_rounded,
            accent: telegramReady,
            dotColor: statusColor,
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: SoneSpace.xs,
              children: [
                Semantics(
                  liveRegion: true,
                  child: Text(
                    statusText,
                    style: telegramSignOutFailed
                        ? SoneType.body.copyWith(
                            color: errorColor,
                            fontWeight: FontWeight.w600,
                          )
                        : SoneType.body.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                if (tg.errorCode case final code? when telegramSignOutFailed)
                  Text(l10n.telegramErrorCode(code), style: SoneType.caption),
                if (!telegramSigningOut && !telegramSignOutFailed)
                  Text(
                    telegramReady
                        ? '${l10n.telegramApiCredentialsReuse} ${l10n.telegramApiCredentialsRequireSignOut}'
                        : l10n.telegramApiCredentialsReuse,
                    style: SoneType.caption,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

final class _SegmentedLanguageControl extends StatelessWidget {
  const _SegmentedLanguageControl({
    required this.compact,
    required this.localeCode,
    required this.onSelect,
  });

  final bool compact;
  final String? localeCode;
  final ValueChanged<Locale?> onSelect;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: SonePalette.background,
        borderRadius: BorderRadius.circular(SoneRadius.control + 2),
        border: Border.all(color: SonePalette.border.withValues(alpha: 0.7)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(3),
        child: Row(
          children: [
            Expanded(
              child: _SegmentOption(
                label: l10n.languageSystem,
                selected: localeCode == null,
                compact: compact,
                onTap: () => onSelect(null),
              ),
            ),
            Expanded(
              child: _SegmentOption(
                label: l10n.languageRussian,
                selected: localeCode == 'ru',
                compact: compact,
                onTap: () => onSelect(const Locale('ru')),
              ),
            ),
            Expanded(
              child: _SegmentOption(
                label: l10n.languageEnglish,
                selected: localeCode == 'en',
                compact: compact,
                onTap: () => onSelect(const Locale('en')),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

final class _SegmentOption extends StatefulWidget {
  const _SegmentOption({
    required this.label,
    required this.selected,
    required this.compact,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final bool compact;
  final VoidCallback onTap;

  @override
  State<_SegmentOption> createState() => _SegmentOptionState();
}

final class _SegmentOptionState extends State<_SegmentOption> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final anim = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 140);
    final palette = SonePalette.of(context);
    return Semantics(
      selected: widget.selected,
      button: true,
      child: SonePressScale(
        pressed: _pressed,
        scale: 0.97,
        child: AnimatedContainer(
          duration: anim,
          curve: Curves.easeOutCubic,
          decoration: BoxDecoration(
            color: widget.selected ? palette.accent : Colors.transparent,
            borderRadius: BorderRadius.circular(SoneRadius.control),
          ),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(SoneRadius.control),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: widget.onTap,
              onHighlightChanged: (value) {
                if (_pressed != value && mounted) {
                  setState(() => _pressed = value);
                }
              },
              hoverColor: widget.selected
                  ? Colors.transparent
                  : SonePalette.hover,
              splashColor: palette.accent.withValues(alpha: 0.14),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minHeight: widget.compact ? 40 : 34,
                ),
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: SoneSpace.sm,
                    ),
                    child: Text(
                      widget.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: SoneType.title.copyWith(
                        fontSize: 13,
                        color: widget.selected
                            ? palette.onAccent
                            : SonePalette.muted,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

final class _AboutSectionBody extends StatelessWidget {
  const _AboutSectionBody({required this.updates, required this.compact});

  final UpdateController? updates;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final updates = this.updates;
    if (updates == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [_BrandIdentityHeader(installed: null, previewBuild: false)],
      );
    }
    return ListenableBuilder(
      listenable: updates,
      builder: (context, _) => _buildUpdate(context, updates),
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
      children: [
        _BrandIdentityHeader(
          installed: updates.installedVersion,
          previewBuild: updates.previewBuild,
        ),
        if (message != null ||
            error != null ||
            status == UpdateStatus.checking ||
            status == UpdateStatus.downloading ||
            status == UpdateStatus.installing ||
            status == UpdateStatus.available) ...[
          const _HairlineDivider(),
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: SoneSpace.lg,
              vertical: SoneSpace.md,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: SoneSpace.sm,
              children: [
                if (message != null && status != UpdateStatus.downloading)
                  Semantics(
                    liveRegion: true,
                    child: Text(message, style: SoneType.body),
                  ),
                if (status == UpdateStatus.downloading)
                  _UpdateDownloadProgress(
                    label: l10n.updateDownloading,
                    progress: updates.progress,
                    percentage: updates.percentage,
                    receivedBytes: updates.receivedBytes,
                    totalBytes: updates.totalBytes,
                  ),
                if (error != null)
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      error,
                      style: problem == UpdateProblem.installPermission
                          ? SoneType.metadata
                          : SoneType.metadata.copyWith(
                              color: Theme.of(context).colorScheme.error,
                            ),
                    ),
                  ),
                if (status == UpdateStatus.available)
                  if (!updates.supportsAndroidInstall)
                    Text(
                      updates.previewBuild
                          ? l10n.updatePreviewHint
                          : l10n.updatePortableHint,
                      style: SoneType.caption,
                    )
                  else if (release?.androidApk == null)
                    Text(l10n.updateNoVerifiedApk, style: SoneType.caption),
              ],
            ),
          ),
        ],
        const _HairlineDivider(),
        _buildActions(context, updates, status, release),
      ],
    );
  }

  Widget _buildActions(
    BuildContext context,
    UpdateController updates,
    UpdateStatus status,
    GitHubRelease? release,
  ) {
    final l10n = AppLocalizations.of(context);
    final Widget? primary;
    if (status == UpdateStatus.available &&
        updates.supportsAndroidInstall &&
        release?.androidApk != null) {
      primary = _ActionChipButton(
        icon: Icons.download_outlined,
        label: l10n.updateDownload,
        accent: true,
        onPressed: updates.download,
      );
    } else if (status == UpdateStatus.ready) {
      primary = _ActionChipButton(
        icon: Icons.install_mobile_outlined,
        label: l10n.updateInstall,
        accent: true,
        onPressed: updates.install,
      );
    } else {
      primary = null;
    }

    final secondary = <Widget>[
      if (release != null && !updates.busy)
        _ActionChipButton(
          icon: Icons.open_in_new,
          label: l10n.updateOpenRelease,
          onPressed: updates.openRelease,
        ),
      if (status != UpdateStatus.ready)
        _ActionChipButton(
          icon: Icons.refresh_rounded,
          label: status == UpdateStatus.checkFailed
              ? l10n.updateRetry
              : l10n.updateCheck,
          spinning: status == UpdateStatus.checking,
          onPressed: updates.busy ? null : updates.check,
        ),
    ];

    if (!compact) {
      return _ActionStrip(children: [?primary, ...secondary]);
    }

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: SoneSpace.lg,
        vertical: SoneSpace.md,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: SoneSpace.sm,
        children: [
          if (primary != null) SizedBox(width: double.infinity, child: primary),
          if (secondary.isNotEmpty)
            Row(
              spacing: SoneSpace.sm,
              children: [
                for (final button in secondary) Expanded(child: button),
              ],
            ),
        ],
      ),
    );
  }
}

final class _UpdateDownloadProgress extends StatelessWidget {
  const _UpdateDownloadProgress({
    required this.label,
    required this.progress,
    required this.percentage,
    required this.receivedBytes,
    required this.totalBytes,
  });

  final String label;
  final double progress;
  final int percentage;
  final int receivedBytes;
  final int? totalBytes;

  static String _formatMb(int bytes) =>
      (bytes / (1024 * 1024)).toStringAsFixed(1);

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final clamped = progress.clamp(0.0, 1.0);
    final total = totalBytes;
    final sizeText = total != null && total > 0
        ? l10n.updateDownloadProgress(
            _formatMb(receivedBytes),
            _formatMb(total),
          )
        : null;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 140);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: SoneSpace.xs,
      children: [
        Semantics(liveRegion: true, child: Text(label, style: SoneType.body)),
        const SizedBox(height: 2),
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Expanded(
              child: sizeText != null
                  ? Text(
                      sizeText,
                      style: SoneType.caption.copyWith(
                        fontFeatures: tabularFigures,
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            Text(
              '$percentage%',
              style: SoneType.title.copyWith(
                color: SonePalette.of(context).accent,
                fontFeatures: tabularFigures,
              ),
            ),
          ],
        ),
        Semantics(
          label: label,
          value: '$percentage%',
          child: Container(
            height: 6,
            decoration: BoxDecoration(
              color: SonePalette.border,
              borderRadius: BorderRadius.circular(999),
            ),
            clipBehavior: Clip.antiAlias,
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: TweenAnimationBuilder<double>(
                tween: Tween(end: clamped),
                duration: duration,
                curve: Curves.easeOutCubic,
                builder: (context, value, _) => FractionallySizedBox(
                  widthFactor: value,
                  heightFactor: 1,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: SonePalette.of(context).accent,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

final class _BrandIdentityHeader extends StatelessWidget {
  const _BrandIdentityHeader({
    required this.installed,
    required this.previewBuild,
  });

  final String? installed;
  final bool previewBuild;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final versionLabel = switch ((installed, previewBuild)) {
      (final v?, true) => '$v (Preview)',
      (final v?, false) => v,
      (null, true) => 'Preview',
      (null, false) => l10n.updateVersionUnavailable,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: SoneSpace.lg,
        vertical: SoneSpace.md,
      ),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        runSpacing: SoneSpace.sm,
        spacing: SoneSpace.md,
        children: [
          const Row(
            mainAxisSize: MainAxisSize.min,
            spacing: SoneSpace.md,
            children: [
              SoneMark(size: 36),
              Text('Sone', style: SoneType.wordmark),
            ],
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            spacing: 2,
            children: [
              Text(l10n.appVersion, style: SoneType.caption),
              Text(
                versionLabel,
                style: SoneType.title.copyWith(fontFeatures: tabularFigures),
              ),
            ],
          ),
        ],
      ),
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
                  fontSize: 13.5,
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

final class _AccentPresetRow extends StatelessWidget {
  const _AccentPresetRow({required this.selected, required this.onSelect});

  final AccentColorPreset selected;
  final ValueChanged<AccentColorPreset> onSelect;

  String _label(AppLocalizations l10n, AccentColorPreset preset) =>
      switch (preset) {
        AccentColorPreset.mint => l10n.accentMint,
        AccentColorPreset.sky => l10n.accentSky,
        AccentColorPreset.lavender => l10n.accentLavender,
        AccentColorPreset.coral => l10n.accentCoral,
        AccentColorPreset.amber => l10n.accentAmber,
        AccentColorPreset.silver => l10n.accentSilver,
      };

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: SoneSpace.lg,
        vertical: SoneSpace.md,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: SoneSpace.md,
        children: [
          Row(
            spacing: SoneSpace.md,
            children: [
              const _LeadingIconBadge(
                icon: Icons.palette_outlined,
                accent: true,
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 2,
                  children: [
                    Text(
                      l10n.accentColor,
                      style: SoneType.body.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(l10n.accentColorHint, style: SoneType.caption),
                  ],
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(left: 34 + SoneSpace.md),
            child: Wrap(
              spacing: SoneSpace.sm,
              runSpacing: SoneSpace.sm,
              children: [
                for (final preset in AccentColorPreset.values)
                  _AccentSwatch(
                    key: ValueKey('accent-preset-${preset.name}'),
                    color: Color(preset.argb),
                    label: _label(l10n, preset),
                    selected: preset == selected,
                    onTap: () => onSelect(preset),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

final class _AccentSwatch extends StatefulWidget {
  const _AccentSwatch({
    required this.color,
    required this.label,
    required this.selected,
    required this.onTap,
    super.key,
  });

  final Color color;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_AccentSwatch> createState() => _AccentSwatchState();
}

final class _AccentSwatchState extends State<_AccentSwatch> {
  bool _pressed = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final checkColor = SoneAccentPalette.fromAccent(widget.color).onAccent;
    final anim = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 140);
    return Semantics(
      button: true,
      selected: widget.selected,
      label: widget.label,
      child: Tooltip(
        message: widget.label,
        child: SonePressScale(
          pressed: _pressed,
          scale: 0.90,
          child: InkWell(
            onTap: widget.onTap,
            onHover: (value) {
              if (_hovered != value && mounted) {
                setState(() => _hovered = value);
              }
            },
            onHighlightChanged: (value) {
              if (_pressed != value && mounted) {
                setState(() => _pressed = value);
              }
            },
            focusColor: SonePalette.of(context).focusOverlay,
            customBorder: const CircleBorder(),
            child: AnimatedContainer(
              duration: anim,
              curve: Curves.easeOutCubic,
              width: 34,
              height: 34,
              padding: const EdgeInsets.all(2.5),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: widget.selected
                      ? SonePalette.foreground
                      : _hovered
                      ? SonePalette.border
                      : Colors.transparent,
                  width: 1.5,
                ),
              ),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: widget.color,
                ),
                child: widget.selected
                    ? Icon(Icons.check_rounded, size: 15, color: checkColor)
                    : null,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> _showSyncAndTransferSheet(
  BuildContext context,
  ShellController model,
) async {
  final l10n = AppLocalizations.of(context);
  final compact = MediaQuery.sizeOf(context).width < 640;
  final body = SingleChildScrollView(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            SoneSpace.lg,
            compact ? SoneSpace.xs : SoneSpace.lg,
            SoneSpace.sm,
            SoneSpace.sm,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  l10n.syncAndTransferTitle,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (!compact)
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
            ],
          ),
        ),
        const Divider(height: 1, color: SonePalette.border),
        if (model.lanSync != null)
          LanSyncSettingsSection(controller: model.lanSync!),
        const Divider(height: 1, color: SonePalette.border),
        Padding(
          padding: const EdgeInsets.all(SoneSpace.lg),
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  key: const ValueKey('settings-transfer-receive'),
                  onPressed: () => showLibraryTransferDialog(
                    context,
                    receive: true,
                    exportLibrary: model.exportLocalLibraryDelta,
                    importLibrary: model.importLocalLibraryDelta,
                  ),
                  icon: const Icon(Icons.qr_code_rounded, size: 18),
                  label: Text(
                    l10n.transferReceiveTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              const SizedBox(width: SoneSpace.sm),
              Expanded(
                child: OutlinedButton.icon(
                  key: const ValueKey('settings-transfer-send'),
                  onPressed: () => showLibraryTransferDialog(
                    context,
                    receive: false,
                    exportLibrary: model.exportLocalLibraryDelta,
                    importLibrary: model.importLocalLibraryDelta,
                  ),
                  icon: Icon(
                    defaultTargetPlatform == TargetPlatform.android
                        ? Icons.qr_code_scanner_rounded
                        : Icons.send_rounded,
                    size: 18,
                  ),
                  label: Text(
                    l10n.transferSendTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    ),
  );

  if (compact) {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: SonePalette.surface,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => FractionallySizedBox(heightFactor: 0.85, child: body),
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
        constraints: const BoxConstraints(maxWidth: 540, maxHeight: 680),
        child: body,
      ),
    ),
  );
}
