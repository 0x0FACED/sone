import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import '../playback_rate.dart';
import 'components.dart';
import 'design.dart';
import 'model.dart';

Key playbackRateOptionKey(double rate) => ValueKey('playback-rate-$rate');

Future<void> showPlaybackSpeedSheet(
  BuildContext context,
  ShellController model,
) {
  final compact = MediaQuery.sizeOf(context).width < 640;
  if (compact) {
    return showModalBottomSheet<void>(
      context: context,
      backgroundColor: SonePalette.surface,
      elevation: 0,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) =>
          SoneSheetKeyboardPadding(child: _PlaybackSpeedSheet(model: model)),
    );
  }
  return showDialog<void>(
    context: context,
    builder: (context) => Dialog(
      backgroundColor: SonePalette.surface,
      elevation: 0,
      insetPadding: const EdgeInsets.all(SoneSpace.lg),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(SoneRadius.panel),
        side: const BorderSide(color: SonePalette.border),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: _PlaybackSpeedSheet(
          model: model,
          showClose: true,
          onClose: () => Navigator.pop(context),
        ),
      ),
    ),
  );
}

final class _PlaybackSpeedSheet extends StatelessWidget {
  const _PlaybackSpeedSheet({
    required this.model,
    this.showClose = false,
    this.onClose,
  });

  final ShellController model;
  final bool showClose;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final palette = SonePalette.of(context);
    return ListenableBuilder(
      listenable: model,
      builder: (context, _) {
        final current = model.playbackRate;
        final active = (current - 1.0).abs() > 1e-9;
        return SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            SoneSpace.lg,
            showClose ? SoneSpace.lg : SoneSpace.xs,
            SoneSpace.lg,
            SoneSpace.lg,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: SoneSpace.sm,
            children: [
              Row(
                spacing: SoneSpace.sm,
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: active
                          ? palette.accent.withValues(alpha: 0.14)
                          : SonePalette.elevated,
                      borderRadius: BorderRadius.circular(SoneRadius.control),
                      border: Border.all(
                        color: active
                            ? palette.accent.withValues(alpha: 0.32)
                            : SonePalette.border,
                      ),
                    ),
                    child: Icon(
                      Icons.speed_rounded,
                      size: 18,
                      color: active ? palette.accent : SonePalette.muted,
                    ),
                  ),
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text(
                        l10n.playbackSpeed,
                        style: SoneType.sectionTitle,
                      ),
                    ),
                  ),
                  if (showClose)
                    SoneIconButton(
                      icon: Icons.close_rounded,
                      tooltip: l10n.close,
                      size: 36,
                      iconSize: 18,
                      onPressed: onClose,
                    ),
                ],
              ),
              const SizedBox(height: SoneSpace.xs),
              for (final rate in playbackRateOptions)
                _PlaybackSpeedOption(
                  rate: rate,
                  selected: (rate - current).abs() < 1e-9,
                  onTap: () {
                    model.setPlaybackRate(rate);
                    Navigator.pop(context);
                  },
                ),
            ],
          ),
        );
      },
    );
  }
}

final class _PlaybackSpeedOption extends StatelessWidget {
  const _PlaybackSpeedOption({
    required this.rate,
    required this.selected,
    required this.onTap,
  });

  final double rate;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final palette = SonePalette.of(context);
    final label = formatPlaybackRate(rate);
    return Semantics(
      selected: selected,
      button: true,
      child: SoneTapCard(
        key: playbackRateOptionKey(rate),
        onTap: onTap,
        radius: SoneRadius.control,
        color: selected ? palette.selected : SonePalette.elevated,
        border: Border.all(
          color: selected
              ? palette.accent.withValues(alpha: 0.42)
              : SonePalette.border,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: SoneSpace.md,
            vertical: 12,
          ),
          child: Row(
            spacing: SoneSpace.sm,
            children: [
              Icon(
                selected ? Icons.check_circle_rounded : Icons.circle_outlined,
                size: 18,
                color: selected ? palette.accent : SonePalette.dim,
              ),
              Text(
                label,
                style: SoneType.title.copyWith(
                  color: selected ? palette.accent : SonePalette.foreground,
                  fontFeatures: tabularFigures,
                ),
              ),
              if ((rate - 1.0).abs() < 1e-9) ...[
                const Spacer(),
                Text(l10n.playbackSpeedNormal, style: SoneType.caption),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
