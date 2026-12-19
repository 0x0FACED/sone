import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import '../transfer/lan_sync.dart';
import '../transfer/lan_sync_controller.dart';
import 'design.dart';

/// Settings panel for Stage 1 continuous LAN discovery and device pairing.
final class LanSyncSettingsSection extends StatefulWidget {
  const LanSyncSettingsSection({required this.controller, super.key});

  final LanSyncController controller;

  @override
  State<LanSyncSettingsSection> createState() => _LanSyncSettingsSectionState();
}

final class _LanSyncSettingsSectionState extends State<LanSyncSettingsSection> {
  SyncPairingRequest? _shownPairing;
  bool _dialogOpen = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_handleControllerChanged);
  }

  @override
  void didUpdateWidget(covariant LanSyncSettingsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_handleControllerChanged);
      widget.controller.addListener(_handleControllerChanged);
      _shownPairing = null;
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleControllerChanged);
    super.dispose();
  }

  void _handleControllerChanged() {
    final pending = widget.controller.pendingPairing;
    if (pending != null &&
        !_dialogOpen &&
        !identical(pending, _shownPairing) &&
        mounted) {
      _shownPairing = pending;
      _dialogOpen = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(_showPairingDialog(pending));
      });
    }
    if (pending == null) {
      _shownPairing = null;
    }
  }

  Future<void> _showPairingDialog(SyncPairingRequest request) async {
    final l10n = AppLocalizations.of(context);
    bool? accepted;
    try {
      accepted = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          backgroundColor: SonePalette.elevated,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(SoneRadius.panel),
          ),
          title: Text(
            request.incoming
                ? l10n.syncPairingIncomingTitle(request.displayName)
                : l10n.syncPairingOutgoingTitle,
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  l10n.syncPairingPrompt(request.displayName),
                  style: Theme.of(
                    context,
                  ).textTheme.bodyMedium?.copyWith(color: SonePalette.muted),
                ),
                const SizedBox(height: SoneSpace.lg),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: SoneSpace.lg,
                    vertical: SoneSpace.md,
                  ),
                  decoration: BoxDecoration(
                    color: SonePalette.surface,
                    borderRadius: BorderRadius.circular(SoneRadius.control),
                    border: Border.all(color: SonePalette.border),
                  ),
                  child: SelectableText(
                    formatPairingCode(request.verificationCode),
                    textAlign: TextAlign.center,
                    key: const ValueKey('sync-pairing-code'),
                    style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                      letterSpacing: 3,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(height: SoneSpace.sm),
                Text(
                  '${request.platform} · ${request.host}:${request.port}',
                  textAlign: TextAlign.center,
                  style: Theme.of(
                    context,
                  ).textTheme.bodySmall?.copyWith(color: SonePalette.dim),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              key: const ValueKey('sync-pairing-reject'),
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(l10n.syncPairingReject),
            ),
            FilledButton(
              key: const ValueKey('sync-pairing-confirm'),
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(l10n.syncPairingConfirm),
            ),
          ],
        ),
      );
    } finally {
      _dialogOpen = false;
      widget.controller.confirmPairing(accepted ?? false);
    }
  }

  Future<void> _showAddByIpDialog() async {
    final l10n = AppLocalizations.of(context);
    final textController = TextEditingController();
    String? error;
    var probing = false;
    try {
      await showDialog<void>(
        context: context,
        builder: (context) => StatefulBuilder(
          builder: (context, setDialogState) {
            Future<void> submit() async {
              if (probing) return;
              setDialogState(() {
                probing = true;
                error = null;
              });
              try {
                await widget.controller.probeEndpoint(textController.text);
                if (context.mounted) Navigator.of(context).pop();
              } on LanSyncException catch (e) {
                if (context.mounted) {
                  setDialogState(() {
                    probing = false;
                    error = e.message;
                  });
                }
              }
            }

            return AlertDialog(
              backgroundColor: SonePalette.elevated,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(SoneRadius.panel),
              ),
              title: Text(l10n.syncAddByIpTitle),
              content: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 360),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      l10n.syncAddByIpHint,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: SonePalette.muted,
                      ),
                    ),
                    const SizedBox(height: SoneSpace.md),
                    TextField(
                      key: const ValueKey('sync-add-ip-input'),
                      controller: textController,
                      autofocus: true,
                      keyboardType: TextInputType.url,
                      decoration: InputDecoration(
                        hintText: l10n.syncAddByIpField,
                        errorText: error,
                      ),
                      onSubmitted: (_) => unawaited(submit()),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: probing ? null : () => Navigator.of(context).pop(),
                  child: Text(l10n.syncPairingReject),
                ),
                FilledButton(
                  key: const ValueKey('sync-add-ip-submit'),
                  onPressed: probing ? null : () => unawaited(submit()),
                  child: Text(l10n.syncProbeAction),
                ),
              ],
            );
          },
        ),
      );
    } finally {
      textController.dispose();
    }
  }

  Future<void> _showEditNameDialog() async {
    final l10n = AppLocalizations.of(context);
    final textController = TextEditingController(
      text: widget.controller.displayName,
    );
    try {
      final saved = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          backgroundColor: SonePalette.elevated,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(SoneRadius.panel),
          ),
          title: Text(l10n.syncEditNameTitle),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  l10n.syncEditNameHint,
                  style: Theme.of(
                    context,
                  ).textTheme.bodyMedium?.copyWith(color: SonePalette.muted),
                ),
                const SizedBox(height: SoneSpace.md),
                TextField(
                  key: const ValueKey('sync-edit-name-input'),
                  controller: textController,
                  autofocus: true,
                  maxLength: 64,
                  onSubmitted: (value) {
                    final trimmed = value.trim();
                    if (trimmed.isNotEmpty) Navigator.of(context).pop(trimmed);
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(l10n.syncPairingReject),
            ),
            FilledButton(
              key: const ValueKey('sync-edit-name-save'),
              onPressed: () {
                final trimmed = textController.text.trim();
                if (trimmed.isNotEmpty) Navigator.of(context).pop(trimmed);
              },
              child: Text(l10n.syncSaveAction),
            ),
          ],
        ),
      );
      if (saved != null && saved.isNotEmpty) {
        await widget.controller.setDisplayName(saved);
      }
    } finally {
      textController.dispose();
    }
  }

  Future<void> _confirmRemovePeer(SyncPeer peer) async {
    final l10n = AppLocalizations.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: SonePalette.elevated,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(SoneRadius.panel),
        ),
        title: Text(l10n.syncRemoveTitle),
        content: Text(l10n.syncRemoveBody(peer.displayName)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(l10n.syncPairingReject),
          ),
          FilledButton(
            key: ValueKey('sync-remove-confirm-${peer.deviceId}'),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(l10n.syncRemoveAction),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      widget.controller.removePeer(peer.deviceId);
    }
  }

  IconData _platformIcon(String platform) => switch (platform) {
    'android' || 'ios' => Icons.smartphone_rounded,
    'macos' || 'windows' || 'linux' => Icons.laptop_rounded,
    _ => Icons.devices_rounded,
  };

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final palette = SonePalette.of(context);
    final theme = Theme.of(context);

    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final controller = widget.controller;
        final shortId = controller.deviceId.length > 8
            ? controller.deviceId.substring(0, 8)
            : controller.deviceId;
        final paired = controller.pairedPeers;
        final unpaired = controller.unpairedPeers;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: SoneSpace.lg,
                vertical: SoneSpace.md,
              ),
              child: Row(
                children: [
                  Icon(Icons.sync_rounded, color: palette.accent, size: 20),
                  const SizedBox(width: SoneSpace.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                l10n.syncThisDevice(controller.displayName),
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            IconButton(
                              key: const ValueKey('sync-edit-name-button'),
                              tooltip: l10n.syncEditNameTitle,
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.only(left: 6),
                              constraints: const BoxConstraints(),
                              icon: const Icon(
                                Icons.edit_outlined,
                                size: 16,
                                color: SonePalette.dim,
                              ),
                              onPressed: () => unawaited(_showEditNameDialog()),
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          controller.isRunning
                              ? l10n.syncDeviceMeta(shortId, controller.tcpPort)
                              : l10n.syncDeviceIdleMeta(shortId),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: SonePalette.dim,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    key: const ValueKey('sync-discovery-switch'),
                    value: controller.isRunning,
                    onChanged: controller.isStarting
                        ? null
                        : (enabled) => unawaited(
                            enabled ? controller.start() : controller.stop(),
                          ),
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
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton.tonalIcon(
                      key: const ValueKey('sync-scan-button'),
                      onPressed: controller.isScanning || controller.isStarting
                          ? null
                          : () => unawaited(controller.refreshDiscovery()),
                      icon: const Icon(Icons.radar_rounded, size: 18),
                      label: Text(
                        controller.isScanning
                            ? l10n.syncScanningAction
                            : l10n.syncScanAction,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  const SizedBox(width: SoneSpace.sm),
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('sync-add-ip-button'),
                      onPressed: _showAddByIpDialog,
                      icon: const Icon(Icons.add_link_rounded, size: 18),
                      label: Text(
                        l10n.syncAddByIpAction,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (controller.isRunning && !controller.broadcastAvailable)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  SoneSpace.lg,
                  0,
                  SoneSpace.lg,
                  SoneSpace.sm,
                ),
                child: Text(
                  l10n.syncBroadcastUnavailable,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: SonePalette.dim,
                  ),
                ),
              ),
            if (controller.lastStatus != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  SoneSpace.lg,
                  0,
                  SoneSpace.lg,
                  SoneSpace.sm,
                ),
                child: Text(
                  controller.lastStatus!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: palette.accent,
                  ),
                ),
              ),
            if (controller.error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  SoneSpace.lg,
                  0,
                  SoneSpace.lg,
                  SoneSpace.sm,
                ),
                child: Text(
                  controller.error!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ),
            if (paired.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  SoneSpace.lg,
                  SoneSpace.sm,
                  SoneSpace.lg,
                  SoneSpace.xs,
                ),
                child: Text(
                  l10n.syncPairedHeader,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: SonePalette.dim,
                  ),
                ),
              ),
              for (final peer in paired)
                Padding(
                  key: ValueKey('sync-paired-${peer.deviceId}'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: SoneSpace.lg,
                    vertical: SoneSpace.sm,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        _platformIcon(peer.platform),
                        color: controller.isPeerOnline(peer.deviceId)
                            ? palette.accent
                            : SonePalette.dim,
                        size: 20,
                      ),
                      const SizedBox(width: SoneSpace.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              peer.displayName,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontWeight: FontWeight.w500,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            Text(
                              '${controller.isPeerOnline(peer.deviceId) ? l10n.syncOnline : l10n.syncOffline}'
                              '${peer.hasEndpoint ? ' · ${peer.endpoint}' : ''}',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: SonePalette.dim,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Tooltip(
                        message: l10n.syncMediaAction,
                        child: InkWell(
                          key: ValueKey('sync-media-${peer.deviceId}'),
                          customBorder: const CircleBorder(),
                          onTap:
                              peer.syncEnabled &&
                                  peer.hasEndpoint &&
                                  !controller.isMediaSyncingPeer(peer.deviceId)
                              ? () => unawaited(
                                  controller
                                      .pushMediaDelta(peer.deviceId)
                                      .catchError((_) {}),
                                )
                              : null,
                          child: SizedBox.square(
                            dimension: 36,
                            child: Center(
                              child:
                                  controller.isMediaSyncingPeer(peer.deviceId)
                                  ? const SizedBox(
                                      width: 17,
                                      height: 17,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : Icon(
                                      Icons.library_music_rounded,
                                      size: 18,
                                      color:
                                          peer.syncEnabled && peer.hasEndpoint
                                          ? SonePalette.foreground
                                          : SonePalette.dim,
                                    ),
                            ),
                          ),
                        ),
                      ),
                      Tooltip(
                        message: l10n.syncNowAction,
                        child: InkWell(
                          key: ValueKey('sync-now-${peer.deviceId}'),
                          customBorder: const CircleBorder(),
                          onTap:
                              peer.syncEnabled &&
                                  peer.hasEndpoint &&
                                  !controller.isSyncingPeer(peer.deviceId)
                              ? () => unawaited(
                                  controller
                                      .syncWithPeer(peer.deviceId)
                                      .catchError(
                                        (_) => (received: 0, sent: 0),
                                      ),
                                )
                              : null,
                          child: SizedBox.square(
                            dimension: 36,
                            child: Center(
                              child: controller.isSyncingPeer(peer.deviceId)
                                  ? const SizedBox(
                                      width: 17,
                                      height: 17,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : Icon(
                                      Icons.sync_rounded,
                                      size: 18,
                                      color:
                                          peer.syncEnabled && peer.hasEndpoint
                                          ? SonePalette.foreground
                                          : SonePalette.dim,
                                    ),
                            ),
                          ),
                        ),
                      ),
                      Tooltip(
                        message: l10n.syncRemoveAction,
                        child: InkWell(
                          key: ValueKey('sync-remove-${peer.deviceId}'),
                          customBorder: const CircleBorder(),
                          onTap: () => unawaited(_confirmRemovePeer(peer)),
                          child: const SizedBox.square(
                            dimension: 36,
                            child: Center(
                              child: Icon(
                                Icons.link_off_rounded,
                                size: 18,
                                color: SonePalette.dim,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 2),
                      Transform.scale(
                        scale: 0.85,
                        alignment: Alignment.centerRight,
                        child: Switch(
                          key: ValueKey('sync-toggle-${peer.deviceId}'),
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                          value: peer.syncEnabled,
                          onChanged: (value) =>
                              controller.setPeerEnabled(peer.deviceId, value),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
            if (unpaired.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  SoneSpace.lg,
                  SoneSpace.sm,
                  SoneSpace.lg,
                  SoneSpace.xs,
                ),
                child: Text(
                  l10n.syncDiscoveredHeader,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: SonePalette.dim,
                  ),
                ),
              ),
              for (final peer in unpaired)
                Padding(
                  key: ValueKey('sync-discovered-${peer.deviceId}'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: SoneSpace.lg,
                    vertical: SoneSpace.sm,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        _platformIcon(peer.platform),
                        color: SonePalette.muted,
                        size: 20,
                      ),
                      const SizedBox(width: SoneSpace.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              peer.displayName,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontWeight: FontWeight.w500,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            Text(
                              '${peer.platform} · ${peer.endpoint}',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: SonePalette.dim,
                              ),
                            ),
                          ],
                        ),
                      ),
                      FilledButton(
                        key: ValueKey('sync-pair-${peer.deviceId}'),
                        onPressed: () => unawaited(
                          controller
                              .pairWith(peer)
                              .catchError(
                                (_) => const SyncPeer(
                                  deviceId: '',
                                  displayName: '',
                                  platform: '',
                                  lastHost: '',
                                  lastPort: 0,
                                  peerKeyBase64: '',
                                  syncEnabled: false,
                                  pairedAt: 0,
                                  lastSeenAt: 0,
                                ),
                              ),
                        ),
                        child: Text(l10n.syncPairAction),
                      ),
                    ],
                  ),
                ),
            ],
            if (paired.isEmpty && unpaired.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  SoneSpace.lg,
                  0,
                  SoneSpace.lg,
                  SoneSpace.md,
                ),
                child: Text(
                  l10n.syncEmptyHint,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: SonePalette.dim,
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
