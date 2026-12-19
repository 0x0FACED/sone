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
  static const _defaultMinutes = 30;
  static const _stepMinutes = 5;
  static const _maxHours = 23;
  static const _maxMinutes = 59;
  static const _maxTotalMinutes = _maxHours * 60 + _maxMinutes;

  final _hoursController = TextEditingController();
  final _minutesController = TextEditingController();
  final _hoursFocus = FocusNode();
  final _minutesFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    final remaining = widget.model.sleepTimerRemaining.value;
    final initialMinutes = remaining == null
        ? _defaultMinutes
        : ((remaining.inSeconds + 59) ~/ 60).clamp(1, _maxTotalMinutes);
    _writeParts(initialMinutes ~/ 60, initialMinutes % 60);
  }

  @override
  void dispose() {
    _hoursController.dispose();
    _minutesController.dispose();
    _hoursFocus.dispose();
    _minutesFocus.dispose();
    super.dispose();
  }

  int _hours() => int.tryParse(_hoursController.text.trim()) ?? 0;

  int _minutes() => int.tryParse(_minutesController.text.trim()) ?? 0;

  int _clampedTotalMinutes() =>
      (_hours().clamp(0, _maxHours) * 60 + _minutes().clamp(0, _maxMinutes))
          .clamp(0, _maxTotalMinutes);

  void _writeParts(int hours, int minutes) {
    final hoursText = hours.toString();
    final minutesText = minutes.toString().padLeft(2, '0');
    _hoursController.value = TextEditingValue(
      text: hoursText,
      selection: TextSelection.collapsed(offset: hoursText.length),
    );
    _minutesController.value = TextEditingValue(
      text: minutesText,
      selection: TextSelection.collapsed(offset: minutesText.length),
    );
  }

  void _selectAll(TextEditingController controller) {
    controller.selection = TextSelection(
      baseOffset: 0,
      extentOffset: controller.text.length,
    );
  }

  void _adjust(int deltaMinutes) {
    final next = (_clampedTotalMinutes() + deltaMinutes).clamp(
      0,
      _maxTotalMinutes,
    );
    _writeParts(next ~/ 60, next % 60);
    setState(() {});
  }

  String? _validationError(AppLocalizations l10n) {
    final hours = _hours();
    final minutes = _minutes();
    if (hours > _maxHours) return l10n.sleepTimerHoursError;
    if (minutes > _maxMinutes) return l10n.sleepTimerMinutesError;
    if (hours == 0 && minutes == 0) return l10n.sleepTimerZeroError;
    return null;
  }

  int? _validTotalMinutes() {
    final hours = _hours();
    final minutes = _minutes();
    if (hours > _maxHours || minutes > _maxMinutes) return null;
    final total = hours * 60 + minutes;
    return total > 0 ? total : null;
  }

  void _apply(AppLocalizations l10n) {
    final total = _validTotalMinutes();
    if (total == null) {
      setState(() {});
      return;
    }
    widget.model.setSleepTimer(Duration(minutes: total));
    Navigator.of(context).pop();
  }

  Widget _unitLabel(String text) => Text(
    text,
    style: SoneType.title.copyWith(
      color: SonePalette.muted,
      fontSize: 16,
      fontWeight: FontWeight.w600,
    ),
  );

  Widget _timeField({
    required Key key,
    required TextEditingController controller,
    required FocusNode focusNode,
    required ValueChanged<String> onSubmitted,
  }) {
    final palette = SonePalette.of(context);
    return SizedBox(
      width: 58,
      height: 62,
      child: TextField(
        key: key,
        controller: controller,
        focusNode: focusNode,
        keyboardType: TextInputType.number,
        textAlign: TextAlign.center,
        textAlignVertical: TextAlignVertical.center,
        cursorColor: palette.accent,
        style: SoneType.title.copyWith(
          color: SonePalette.foreground,
          fontSize: 28,
          fontWeight: FontWeight.w600,
          height: 1.1,
          fontFeatures: tabularFigures,
        ),
        inputFormatters: [
          FilteringTextInputFormatter.digitsOnly,
          LengthLimitingTextInputFormatter(2),
        ],
        decoration: const InputDecoration(
          counterText: '',
          contentPadding: EdgeInsets.zero,
        ),
        onTap: () => _selectAll(controller),
        onChanged: (_) => setState(() {}),
        onSubmitted: onSubmitted,
      ),
    );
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
        final error = _validationError(l10n);
        final canStart = error == null;
        final clampedTotal = _clampedTotalMinutes();
        final canDecrease = clampedTotal > 0;
        final canIncrease = clampedTotal < _maxTotalMinutes;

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
                        const SizedBox(height: SoneSpace.xs),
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
                      SizedBox(
                        height: widget.compact ? SoneSpace.xs : SoneSpace.md,
                      ),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          SoneIconButton(
                            key: const ValueKey('sleep-timer-decrease'),
                            icon: Icons.remove_rounded,
                            tooltip: l10n.sleepTimerDecreaseFive,
                            onPressed: canDecrease
                                ? () => _adjust(-_stepMinutes)
                                : null,
                            size: 46,
                            iconSize: 24,
                            backgroundColor: SonePalette.elevated,
                          ),
                          const SizedBox(width: SoneSpace.xs),
                          Expanded(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.center,
                                children: [
                                  _unitLabel(l10n.sleepTimerHoursUnit),
                                  const SizedBox(width: SoneSpace.xs),
                                  _timeField(
                                    key: const ValueKey(
                                      'sleep-timer-hours-input',
                                    ),
                                    controller: _hoursController,
                                    focusNode: _hoursFocus,
                                    onSubmitted: (_) =>
                                        _minutesFocus.requestFocus(),
                                  ),
                                  const SizedBox(width: SoneSpace.md),
                                  _unitLabel(l10n.sleepTimerMinutesUnit),
                                  const SizedBox(width: SoneSpace.xs),
                                  _timeField(
                                    key: const ValueKey(
                                      'sleep-timer-minutes-input',
                                    ),
                                    controller: _minutesController,
                                    focusNode: _minutesFocus,
                                    onSubmitted: (_) => _apply(l10n),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: SoneSpace.xs),
                          SoneIconButton(
                            key: const ValueKey('sleep-timer-increase'),
                            icon: Icons.add_rounded,
                            tooltip: l10n.sleepTimerIncreaseFive,
                            onPressed: canIncrease
                                ? () => _adjust(_stepMinutes)
                                : null,
                            size: 46,
                            iconSize: 24,
                            backgroundColor: SonePalette.elevated,
                          ),
                        ],
                      ),
                      SizedBox(
                        height: 20,
                        child: error == null
                            ? null
                            : Center(
                                child: Text(
                                  error,
                                  textAlign: TextAlign.center,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: SoneType.caption.copyWith(
                                    color: theme.colorScheme.error,
                                    fontSize: 11.5,
                                  ),
                                ),
                              ),
                      ),
                      SizedBox(
                        height: widget.compact ? SoneSpace.xs : SoneSpace.md,
                      ),
                      FilledButton(
                        key: const ValueKey('sleep-timer-custom-start'),
                        onPressed: canStart ? () => _apply(l10n) : null,
                        style: FilledButton.styleFrom(
                          minimumSize: const Size.fromHeight(48),
                        ),
                        child: Text(l10n.sleepTimerStart),
                      ),
                      const SizedBox(height: SoneSpace.xs),
                      OutlinedButton.icon(
                        key: const ValueKey('sleep-timer-end-of-track'),
                        onPressed: () {
                          widget.model.setSleepTimerEndOfTrack();
                          Navigator.of(context).pop();
                        },
                        icon: Icon(
                          endOfTrack
                              ? Icons.check_rounded
                              : Icons.music_note_rounded,
                          size: 18,
                        ),
                        label: Text(l10n.sleepTimerEndOfTrack),
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size.fromHeight(44),
                          foregroundColor: endOfTrack
                              ? palette.accent
                              : SonePalette.muted,
                          side: BorderSide(
                            color: endOfTrack
                                ? palette.accent.withValues(alpha: 0.55)
                                : SonePalette.cardBorder,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
