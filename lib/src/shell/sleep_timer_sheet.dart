import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/generated/app_localizations.dart';
import 'components.dart';
import 'design.dart';
import 'model.dart';

String formatSleepRemaining(Duration duration) {
  final totalSeconds = duration.inSeconds.clamp(0, 99 * 3600);
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  if (hours > 0) {
    return '$hours:${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}';
  }
  return '${minutes.toString().padLeft(2, '0')}:'
      '${seconds.toString().padLeft(2, '0')}';
}

/// Opens the sleep timer picker as a bottom sheet on mobile or dialog on desktop.
Future<void> showSleepTimerSheet(
  BuildContext context,
  ShellController model,
) async {
  final compact = MediaQuery.sizeOf(context).width < 640;
  final content = _SleepTimerSheetBody(model: model, compact: compact);
  if (compact) {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: SonePalette.surface,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => SoneSheetKeyboardPadding(child: content),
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
        constraints: const BoxConstraints(maxWidth: 400),
        child: content,
      ),
    ),
  );
}

final class _SleepTimerSheetBody extends StatefulWidget {
  const _SleepTimerSheetBody({required this.model, required this.compact});

  final ShellController model;
  final bool compact;

  @override
  State<_SleepTimerSheetBody> createState() => _SleepTimerSheetBodyState();
}

final class _SleepTimerSheetBodyState extends State<_SleepTimerSheetBody> {
  static const _presets = [15, 30, 45, 60, 90];
  final _customController = TextEditingController();
  String? _customError;

  @override
  void dispose() {
    _customController.dispose();
    super.dispose();
  }

  void _applyCustom() {
    final minutes = int.tryParse(_customController.text.trim());
    if (minutes == null || minutes < 1 || minutes > 480) {
      setState(() {
        _customError = AppLocalizations.of(context).sleepTimerCustomError;
      });
      return;
    }
    widget.model.setSleepTimer(Duration(minutes: minutes));
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final palette = SonePalette.of(context);
    final theme = Theme.of(context);

    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.model.sleepTimerRemaining,
        widget.model.sleepTimerEndOfTrack,
      ]),
      builder: (context, _) {
        final remaining = widget.model.sleepTimerRemaining.value;
        final endOfTrack = widget.model.sleepTimerEndOfTrack.value;
        final active = remaining != null || endOfTrack;

        return Padding(
          padding: EdgeInsets.fromLTRB(
            SoneSpace.lg,
            widget.compact ? SoneSpace.xs : SoneSpace.lg,
            SoneSpace.lg,
            SoneSpace.lg,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    active ? Icons.bedtime_rounded : Icons.bedtime_outlined,
                    size: 20,
                    color: active ? palette.accent : SonePalette.muted,
                  ),
                  const SizedBox(width: SoneSpace.sm),
                  Expanded(
                    child: Text(
                      l10n.sleepTimerTitle,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (!widget.compact)
                    IconButton(
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close_rounded, size: 18),
                    ),
                ],
              ),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (active) ...[
                        const SizedBox(height: SoneSpace.sm),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: SoneSpace.md,
                            vertical: SoneSpace.sm,
                          ),
                          decoration: BoxDecoration(
                            color: SonePalette.elevated,
                            borderRadius: BorderRadius.circular(
                              SoneRadius.control,
                            ),
                            border: Border.all(color: SonePalette.cardBorder),
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  endOfTrack
                                      ? l10n.sleepTimerActiveEndOfTrack
                                      : l10n.sleepTimerActiveCountdown(
                                          formatSleepRemaining(remaining!),
                                        ),
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    color: palette.accent,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              TextButton(
                                key: const ValueKey('sleep-timer-cancel'),
                                onPressed: () {
                                  widget.model.cancelSleepTimer();
                                  Navigator.of(context).pop();
                                },
                                child: Text(l10n.sleepTimerCancel),
                              ),
                            ],
                          ),
                        ),
                      ],
                      const SizedBox(height: SoneSpace.md),
                      Wrap(
                        spacing: SoneSpace.sm,
                        runSpacing: SoneSpace.sm,
                        children: [
                          for (final minutes in _presets)
                            ChoiceChip(
                              key: ValueKey('sleep-timer-preset-$minutes'),
                              label: Text(l10n.sleepTimerMinutes(minutes)),
                              selected: false,
                              onSelected: (_) {
                                widget.model.setSleepTimer(
                                  Duration(minutes: minutes),
                                );
                                Navigator.of(context).pop();
                              },
                            ),
                          ChoiceChip(
                            key: const ValueKey('sleep-timer-end-of-track'),
                            label: Text(l10n.sleepTimerEndOfTrack),
                            selected: endOfTrack,
                            onSelected: (_) {
                              widget.model.setSleepTimerEndOfTrack();
                              Navigator.of(context).pop();
                            },
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: SoneSpace.md),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('sleep-timer-custom-input'),
                      controller: _customController,
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: InputDecoration(
                        hintText: l10n.sleepTimerCustomHint,
                        errorText: _customError,
                        isDense: true,
                      ),
                      onChanged: (_) {
                        if (_customError != null) {
                          setState(() => _customError = null);
                        }
                      },
                      onSubmitted: (_) => _applyCustom(),
                    ),
                  ),
                  const SizedBox(width: SoneSpace.sm),
                  FilledButton(
                    key: const ValueKey('sleep-timer-custom-start'),
                    onPressed: _applyCustom,
                    child: Text(l10n.sleepTimerStart),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}
