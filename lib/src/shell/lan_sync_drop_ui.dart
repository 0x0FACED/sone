import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import '../transfer/lan_sync.dart';
import '../transfer/lan_sync_controller.dart';
import 'design.dart';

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

IconData _platformIcon(String platform) => switch (platform) {
  'android' || 'ios' => Icons.smartphone_rounded,
  'macos' || 'windows' || 'linux' => Icons.laptop_rounded,
  _ => Icons.devices_rounded,
};

/// Shows a non-intrusive top-right cluster matching `_SettingsGroup` borders:
/// incoming track offer badge (left, only when offers are queued) and an
/// optional folder-rescan button (right).
final class IncomingDropBadgeOverlay extends StatelessWidget {
  const IncomingDropBadgeOverlay({
    required this.controller,
    required this.child,
    this.onRescan,
    this.rescanning = false,
    this.rightInset = 0,
    super.key,
  });

  final LanSyncController? controller;
  final Widget child;
  final VoidCallback? onRescan;
  final bool rescanning;

  /// Additional trailing inset, e.g. to align with the main pane when the
  /// pinned Now Playing panel occupies the right side of the desktop layout.
  final double rightInset;

  @override
  Widget build(BuildContext context) {
    final sync = controller;
    if (sync == null && onRescan == null) return child;
    final listenable = sync;
    final l10n = AppLocalizations.of(context);
    final pad = MediaQuery.sizeOf(context).width < 640
        ? SoneSpace.lg
        : SoneSpace.xl;

    Widget buildCluster(int count) {
      if (count == 0 && onRescan == null) return const SizedBox.shrink();
      return SafeArea(
        child: Align(
          alignment: Alignment.topRight,
          child: Padding(
            padding: EdgeInsets.only(top: pad, right: pad + rightInset),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (count > 0 && sync != null) ...[
                  Material(
                    color: SonePalette.surface,
                    elevation: 4,
                    shadowColor: Colors.black54,
                    borderRadius: BorderRadius.circular(SoneRadius.panel),
                    child: InkWell(
                      key: const ValueKey('incoming-drop-badge'),
                      borderRadius: BorderRadius.circular(SoneRadius.panel),
                      onTap: () =>
                          unawaited(showIncomingOffersDialog(context, sync)),
                      child: Container(
                        height: 36,
                        padding: const EdgeInsets.symmetric(
                          horizontal: SoneSpace.md,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.move_to_inbox_rounded,
                              size: 16,
                              color: SonePalette.of(context).accent,
                            ),
                            const SizedBox(width: SoneSpace.xs + 2),
                            Text(
                              '$count',
                              style: Theme.of(context).textTheme.labelMedium
                                  ?.copyWith(
                                    color: SonePalette.foreground,
                                    fontWeight: FontWeight.w700,
                                  ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (onRescan != null) const SizedBox(width: SoneSpace.sm),
                ],
                if (onRescan != null)
                  Material(
                    type: MaterialType.transparency,
                    child: InkWell(
                      key: const ValueKey('top-right-rescan-button'),
                      customBorder: const CircleBorder(),
                      onTap: rescanning ? null : onRescan,
                      child: Tooltip(
                        message: l10n.rescanFolders,
                        child: SizedBox.square(
                          dimension: 36,
                          child: Center(
                            child: rescanning
                                ? const SizedBox(
                                    width: 15,
                                    height: 15,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(
                                    Icons.refresh_rounded,
                                    size: 20,
                                    color: SonePalette.muted,
                                  ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    }

    if (listenable == null) {
      return Stack(fit: StackFit.expand, children: [child, buildCluster(0)]);
    }
    return ListenableBuilder(
      listenable: listenable,
      builder: (context, _) => Stack(
        fit: StackFit.expand,
        children: [child, buildCluster(listenable.pendingTrackOffers.length)],
      ),
    );
  }
}

/// Opens a dialog listing all queued incoming track offers.
Future<void> showIncomingOffersDialog(
  BuildContext context,
  LanSyncController controller,
) async {
  await showDialog<void>(
    context: context,
    builder: (context) => Dialog(
      backgroundColor: SonePalette.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(SoneRadius.panel),
        side: BorderSide(color: SonePalette.cardBorder),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440, maxHeight: 520),
        child: ListenableBuilder(
          listenable: controller,
          builder: (context, _) {
            final l10n = AppLocalizations.of(context);
            final palette = SonePalette.of(context);
            final offers = controller.pendingTrackOffers;
            if (offers.isEmpty) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (context.mounted && Navigator.of(context).canPop()) {
                  Navigator.of(context).pop();
                }
              });
            }
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    SoneSpace.lg,
                    SoneSpace.lg,
                    SoneSpace.sm,
                    SoneSpace.sm,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          l10n.dropIncomingTitle,
                          style: Theme.of(context).textTheme.titleMedium
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      IconButton(
                        onPressed: () => Navigator.of(context).pop(),
                        icon: const Icon(Icons.close_rounded, size: 18),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1, color: SonePalette.border),
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: offers.length,
                    separatorBuilder: (_, _) => const Divider(
                      height: 1,
                      indent: SoneSpace.lg,
                      endIndent: SoneSpace.lg,
                      color: SonePalette.fieldBorder,
                    ),
                    itemBuilder: (context, index) {
                      final offer = offers[index];
                      return Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: SoneSpace.lg,
                          vertical: SoneSpace.sm,
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.music_note_rounded,
                              color: palette.accent,
                              size: 20,
                            ),
                            const SizedBox(width: SoneSpace.md),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    offer.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(context)
                                        .textTheme
                                        .bodyMedium
                                        ?.copyWith(fontWeight: FontWeight.w600),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    [
                                      offer.senderName,
                                      if (offer.artist.trim().isNotEmpty)
                                        offer.artist.trim(),
                                      _formatBytes(offer.sizeBytes),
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
                              tooltip: l10n.dropDeclineAction,
                              onPressed: () =>
                                  controller.respondToTrackOffer(offer, false),
                              icon: const Icon(
                                Icons.close_rounded,
                                size: 18,
                                color: SonePalette.dim,
                              ),
                            ),
                            IconButton(
                              tooltip: l10n.dropAcceptAction,
                              onPressed: () =>
                                  controller.respondToTrackOffer(offer, true),
                              icon: Icon(
                                Icons.check_rounded,
                                size: 20,
                                color: palette.accent,
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
                if (offers.length > 1) ...[
                  const Divider(height: 1, color: SonePalette.border),
                  Padding(
                    padding: const EdgeInsets.all(SoneSpace.md),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TextButton(
                          onPressed: () =>
                              controller.respondToAllTrackOffers(false),
                          child: Text(l10n.dropDeclineAction),
                        ),
                        const SizedBox(width: SoneSpace.sm),
                        FilledButton(
                          onPressed: () =>
                              controller.respondToAllTrackOffers(true),
                          child: Text(l10n.dropAcceptAction),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            );
          },
        ),
      ),
    ),
  );
}

/// Shows a device picker to send a single local track directly over LAN.
Future<void> showSendTrackToDeviceDialog(
  BuildContext context, {
  required LanSyncController controller,
  required String filePath,
  required String title,
  required String artist,
}) async {
  unawaited(controller.refreshDiscovery());
  await showDialog<void>(
    context: context,
    builder: (_) => Dialog(
      backgroundColor: SonePalette.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(SoneRadius.panel),
        side: BorderSide(color: SonePalette.cardBorder),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420, maxHeight: 500),
        child: _SendTrackDialogBody(
          controller: controller,
          filePath: filePath,
          title: title,
          artist: artist,
        ),
      ),
    ),
  );
}

final class _SendTrackDialogBody extends StatefulWidget {
  const _SendTrackDialogBody({
    required this.controller,
    required this.filePath,
    required this.title,
    required this.artist,
  });

  final LanSyncController controller;
  final String filePath;
  final String title;
  final String artist;

  @override
  State<_SendTrackDialogBody> createState() => _SendTrackDialogBodyState();
}

final class _SendTrackDialogBodyState extends State<_SendTrackDialogBody> {
  String? _sendingToId;
  String? _message;
  bool _isError = false;

  Future<void> _send(
    String deviceId,
    String host,
    int port,
    String name,
  ) async {
    if (_sendingToId != null) return;
    final l10n = AppLocalizations.of(context);
    setState(() {
      _sendingToId = deviceId;
      _message = l10n.dropWaiting(name);
      _isError = false;
    });
    try {
      final accepted = await widget.controller.sendTrackToDevice(
        host: host,
        port: port,
        filePath: widget.filePath,
        title: widget.title,
        artist: widget.artist,
      );
      if (!mounted) return;
      setState(() {
        _sendingToId = null;
        _message = accepted ? l10n.dropSent(name) : l10n.dropDeclined(name);
        _isError = !accepted;
      });
    } on LanSyncException catch (e) {
      if (!mounted) return;
      setState(() {
        _sendingToId = null;
        _message = e.message;
        _isError = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final palette = SonePalette.of(context);
    final theme = Theme.of(context);

    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final devices = widget.controller.reachableDevices;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                SoneSpace.lg,
                SoneSpace.lg,
                SoneSpace.sm,
                SoneSpace.sm,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.dropSendTitle,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          widget.title,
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
                    tooltip: l10n.syncScanAction,
                    onPressed: widget.controller.isScanning
                        ? null
                        : () => unawaited(widget.controller.refreshDiscovery()),
                    icon: const Icon(Icons.radar_rounded, size: 18),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, size: 18),
                  ),
                ],
              ),
            ),
            if (_message != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  SoneSpace.lg,
                  0,
                  SoneSpace.lg,
                  SoneSpace.sm,
                ),
                child: Text(
                  _message!,
                  style: SoneType.caption.copyWith(
                    color: _isError ? theme.colorScheme.error : palette.accent,
                  ),
                ),
              ),
            const Divider(height: 1, color: SonePalette.border),
            Flexible(
              child: devices.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(SoneSpace.xl),
                      child: Text(
                        l10n.dropNoDevices,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: SonePalette.muted,
                        ),
                      ),
                    )
                  : ListView.separated(
                      shrinkWrap: true,
                      itemCount: devices.length,
                      separatorBuilder: (_, _) => const Divider(
                        height: 1,
                        indent: SoneSpace.lg,
                        endIndent: SoneSpace.lg,
                        color: SonePalette.fieldBorder,
                      ),
                      itemBuilder: (context, index) {
                        final device = devices[index];
                        final sendingHere = _sendingToId == device.deviceId;
                        return ListTile(
                          leading: Icon(
                            _platformIcon(device.platform),
                            color: device.paired
                                ? palette.accent
                                : SonePalette.muted,
                          ),
                          title: Text(
                            device.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            '${device.platform} · ${device.host}:${device.port}',
                            style: SoneType.caption.copyWith(
                              color: SonePalette.dim,
                            ),
                          ),
                          trailing: sendingHere
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : FilledButton(
                                  key: ValueKey('drop-send-${device.deviceId}'),
                                  onPressed: _sendingToId != null
                                      ? null
                                      : () => _send(
                                          device.deviceId,
                                          device.host,
                                          device.port,
                                          device.displayName,
                                        ),
                                  child: Text(l10n.dropSendAction),
                                ),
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
