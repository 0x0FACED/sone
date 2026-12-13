import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import '../equalizer.dart';
import 'components.dart';
import 'design.dart';
import 'model.dart';

String equalizerBuiltInPresetLabel(AppLocalizations l10n, String id) =>
    switch (id) {
      EqualizerPrefs.flatPresetId => l10n.equalizerPresetFlat,
      EqualizerPrefs.bassPresetId => l10n.equalizerPresetBass,
      EqualizerPrefs.vocalPresetId => l10n.equalizerPresetVocal,
      EqualizerPrefs.rockPresetId => l10n.equalizerPresetRock,
      EqualizerPrefs.electronicPresetId => l10n.equalizerPresetElectronic,
      EqualizerPrefs.softPresetId => l10n.equalizerPresetSoft,
      _ => id,
    };

String equalizerStatusLabel(AppLocalizations l10n, EqualizerPrefs prefs) {
  if (!prefs.enabled) return l10n.equalizerOff;
  final preset = prefs.findPreset(prefs.presetId);
  if (preset == null) return l10n.equalizerCustom;
  return preset.isCustom
      ? preset.name
      : equalizerBuiltInPresetLabel(l10n, preset.id);
}

Future<void> showEqualizerSheet(BuildContext context, ShellController model) {
  final wide = MediaQuery.sizeOf(context).width >= 640;
  if (wide) {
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
          constraints: const BoxConstraints(maxWidth: 680),
          child: _EqualizerContent(
            model: model,
            showClose: true,
            onClose: () => Navigator.pop(context),
          ),
        ),
      ),
    );
  }
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: SonePalette.surface,
    elevation: 0,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (context) => SafeArea(
      top: false,
      child: _EqualizerContent(
        model: model,
        showClose: false,
        onClose: () => Navigator.pop(context),
      ),
    ),
  );
}

final class _EqualizerContent extends StatelessWidget {
  const _EqualizerContent({
    required this.model,
    required this.showClose,
    required this.onClose,
  });

  final ShellController model;
  final bool showClose;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final palette = SonePalette.of(context);
    return RepaintBoundary(
      child: ValueListenableBuilder<EqualizerPrefs>(
        valueListenable: model.equalizer,
        builder: (context, prefs, _) {
          return LayoutBuilder(
            builder: (context, constraints) {
              final tenBands = constraints.maxWidth >= 520;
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
                  spacing: SoneSpace.md,
                  children: [
                    Row(
                      spacing: SoneSpace.sm,
                      children: [
                        Container(
                          width: 34,
                          height: 34,
                          decoration: BoxDecoration(
                            color: prefs.enabled
                                ? palette.accent.withValues(alpha: 0.14)
                                : SonePalette.elevated,
                            borderRadius: BorderRadius.circular(
                              SoneRadius.control,
                            ),
                            border: Border.all(
                              color: prefs.enabled
                                  ? palette.accent.withValues(alpha: 0.32)
                                  : SonePalette.border,
                            ),
                          ),
                          child: Icon(
                            Icons.equalizer_rounded,
                            size: 18,
                            color: prefs.enabled
                                ? palette.accent
                                : SonePalette.muted,
                          ),
                        ),
                        Expanded(
                          child: Text(
                            l10n.equalizerTitle,
                            style: SoneType.sectionTitle,
                          ),
                        ),
                        SoneIconButton(
                          key: const ValueKey('eq-reset-button'),
                          icon: Icons.refresh_rounded,
                          tooltip: l10n.equalizerReset,
                          size: 36,
                          iconSize: 18,
                          onPressed: prefs.enabled
                              ? model.resetEqualizer
                              : null,
                        ),
                        Switch(
                          key: const ValueKey('eq-enable-switch'),
                          value: prefs.enabled,
                          onChanged: model.setEqualizerEnabled,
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
                    _PresetStrip(model: model, prefs: prefs),
                    AnimatedOpacity(
                      opacity: prefs.enabled ? 1 : 0.48,
                      duration: MediaQuery.disableAnimationsOf(context)
                          ? Duration.zero
                          : const Duration(milliseconds: 160),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: SonePalette.background.withValues(alpha: 0.55),
                          borderRadius: BorderRadius.circular(SoneRadius.panel),
                          border: Border.all(color: SonePalette.border),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(
                            SoneSpace.md,
                            SoneSpace.md,
                            SoneSpace.md,
                            SoneSpace.sm,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: SoneSpace.md,
                            children: [
                              _PreampRow(model: model, prefs: prefs),
                              const Divider(height: 1),
                              _BandsGrid(
                                model: model,
                                prefs: prefs,
                                tenBands: tenBands,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }
}

final class _PresetStrip extends StatelessWidget {
  const _PresetStrip({required this.model, required this.prefs});

  final ShellController model;
  final EqualizerPrefs prefs;

  Future<void> _promptSavePreset(BuildContext context) async {
    final current = prefs.findPreset(prefs.presetId);
    final initialName = current != null && current.isCustom ? current.name : '';
    final name = await showDialog<String>(
      context: context,
      builder: (context) => _SavePresetDialog(initialName: initialName),
    );
    if (name != null && name.isNotEmpty) {
      model.saveCustomEqualizerPreset(name);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final palette = SonePalette.of(context);
    final customSelected = prefs.presetId == null;
    return Wrap(
      spacing: SoneSpace.xs + 2,
      runSpacing: SoneSpace.xs + 2,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (customSelected)
          _PresetChip(
            key: const ValueKey('eq-preset-unsaved'),
            label: l10n.equalizerCustom,
            selected: true,
            accent: palette,
            onTap: null,
          ),
        for (final preset in EqualizerPrefs.builtInPresets)
          _PresetChip(
            key: ValueKey('eq-preset-${preset.id}'),
            label: equalizerBuiltInPresetLabel(l10n, preset.id),
            selected: prefs.presetId == preset.id,
            accent: palette,
            onTap: () => model.selectEqualizerPreset(preset.id),
          ),
        for (final preset in prefs.customPresets)
          _PresetChip(
            key: ValueKey('eq-preset-${preset.id}'),
            label: preset.name,
            selected: prefs.presetId == preset.id,
            accent: palette,
            onTap: () => model.selectEqualizerPreset(preset.id),
            onDelete: () => model.deleteCustomEqualizerPreset(preset.id),
            deleteTooltip: l10n.equalizerDeletePreset,
          ),
        Material(
          color: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(SoneRadius.control),
            side: const BorderSide(color: SonePalette.border),
          ),
          child: InkWell(
            key: const ValueKey('eq-save-preset-button'),
            onTap: () => unawaited(_promptSavePreset(context)),
            borderRadius: BorderRadius.circular(SoneRadius.control),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: SoneSpace.md,
                vertical: 6,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 5,
                children: [
                  const Icon(
                    Icons.bookmark_add_outlined,
                    size: 14,
                    color: SonePalette.muted,
                  ),
                  Text(
                    l10n.equalizerSavePreset,
                    style: SoneType.caption.copyWith(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: SonePalette.foreground,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

final class _PresetChip extends StatelessWidget {
  const _PresetChip({
    required this.label,
    required this.selected,
    required this.accent,
    required this.onTap,
    this.onDelete,
    this.deleteTooltip,
    super.key,
  });

  final String label;
  final bool selected;
  final SoneAccentPalette accent;
  final VoidCallback? onTap;
  final VoidCallback? onDelete;
  final String? deleteTooltip;

  @override
  Widget build(BuildContext context) {
    final bg = selected ? accent.selected : SonePalette.elevated;
    final borderColor = selected ? accent.accent : SonePalette.border;
    final textColor = selected ? accent.accent : SonePalette.foreground;
    return Material(
      color: bg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(SoneRadius.control),
        side: BorderSide(color: borderColor),
      ),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(SoneRadius.control),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            SoneSpace.md,
            6,
            onDelete == null ? SoneSpace.md : SoneSpace.xs + 2,
            6,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 4,
            children: [
              Text(
                label,
                style: SoneType.caption.copyWith(
                  fontSize: 12.5,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: textColor,
                ),
              ),
              if (onDelete != null)
                Tooltip(
                  message: deleteTooltip ?? '',
                  child: InkResponse(
                    key: key == null
                        ? null
                        : ValueKey('${(key! as ValueKey).value}-delete'),
                    onTap: onDelete,
                    radius: 14,
                    child: Padding(
                      padding: const EdgeInsets.all(2),
                      child: Icon(
                        Icons.close_rounded,
                        size: 14,
                        color: selected ? accent.accent : SonePalette.muted,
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
}

final class _PreampRow extends StatelessWidget {
  const _PreampRow({required this.model, required this.prefs});

  final ShellController model;
  final EqualizerPrefs prefs;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final palette = SonePalette.of(context);
    final enabled = prefs.enabled;
    return Row(
      spacing: SoneSpace.sm,
      children: [
        Text(
          l10n.equalizerPreamp,
          style: SoneType.caption.copyWith(
            fontWeight: FontWeight.w600,
            color: enabled ? SonePalette.foreground : SonePalette.muted,
          ),
        ),
        Expanded(
          child: SliderTheme(
            data: Theme.of(context).sliderTheme.copyWith(
              trackHeight: 4,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
              tickMarkShape: SliderTickMarkShape.noTickMark,
              showValueIndicator: ShowValueIndicator.never,
            ),
            child: Slider(
              key: const ValueKey('eq-preamp-slider'),
              value: prefs.preampDb,
              min: EqualizerPrefs.minDb,
              max: EqualizerPrefs.maxDb,
              divisions: 48,
              onChanged: enabled ? model.setEqualizerPreamp : null,
            ),
          ),
        ),
        SizedBox(
          width: 58,
          child: GestureDetector(
            onTap: enabled ? () => model.setEqualizerPreamp(0) : null,
            child: Text(
              '${_formatDb(prefs.preampDb)} dB',
              key: const ValueKey('eq-preamp-value'),
              textAlign: TextAlign.end,
              style: SoneType.time.copyWith(
                fontWeight: FontWeight.w600,
                color: prefs.preampDb == 0 || !enabled
                    ? SonePalette.muted
                    : palette.accent,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

final class _BandsGrid extends StatelessWidget {
  const _BandsGrid({
    required this.model,
    required this.prefs,
    required this.tenBands,
  });

  final ShellController model;
  final EqualizerPrefs prefs;
  final bool tenBands;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final palette = SonePalette.of(context);
    final count = tenBands
        ? EqualizerPrefs.bandCount
        : EqualizerPrefs.fiveBandCount;
    final labels = tenBands
        ? EqualizerPrefs.bandLabels
        : EqualizerPrefs.fiveBandLabels;
    final sliderHeight = tenBands ? 196.0 : 176.0;
    final baseSlider = Theme.of(context).sliderTheme;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Padding(
          padding: const EdgeInsets.only(
            right: SoneSpace.xs,
            top: 22,
            bottom: 22,
          ),
          child: SizedBox(
            height: sliderHeight,
            child: const Column(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text('+12', style: SoneType.time),
                Text('0', style: SoneType.time),
                Text('-12', style: SoneType.time),
              ],
            ),
          ),
        ),
        for (var i = 0; i < count; i++)
          Expanded(
            child: _BandColumn(
              key: ValueKey('eq-band-col-$count-$i'),
              sliderKey: ValueKey('eq-band-slider-$i'),
              valueKey: ValueKey('eq-band-value-$i'),
              label: labels[i],
              semanticLabel: l10n.equalizerHz(labels[i]),
              value: tenBands ? prefs.bands[i] : prefs.fiveBandValue(i),
              enabled: prefs.enabled,
              height: sliderHeight,
              accent: palette,
              baseTheme: baseSlider,
              onChanged: (db) => tenBands
                  ? model.setEqualizerBand(i, db)
                  : model.setEqualizerFiveBand(i, db),
            ),
          ),
      ],
    );
  }
}

final class _BandColumn extends StatelessWidget {
  const _BandColumn({
    required this.sliderKey,
    required this.valueKey,
    required this.label,
    required this.semanticLabel,
    required this.value,
    required this.enabled,
    required this.height,
    required this.accent,
    required this.baseTheme,
    required this.onChanged,
    super.key,
  });

  final Key sliderKey;
  final Key valueKey;
  final String label;
  final String semanticLabel;
  final double value;
  final bool enabled;
  final double height;
  final SoneAccentPalette accent;
  final SliderThemeData baseTheme;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    final activeColor = value != 0 && enabled
        ? accent.accent
        : SonePalette.muted;
    return Semantics(
      label: semanticLabel,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 4,
        children: [
          GestureDetector(
            onTap: enabled ? () => onChanged(0) : null,
            child: SizedBox(
              height: 18,
              child: Center(
                child: Text(
                  _formatDb(value),
                  key: valueKey,
                  style: SoneType.time.copyWith(
                    fontSize: 10.5,
                    fontWeight: value != 0 ? FontWeight.w700 : FontWeight.w500,
                    color: activeColor,
                  ),
                ),
              ),
            ),
          ),
          SizedBox(
            height: height,
            child: Stack(
              alignment: Alignment.center,
              children: [
                IgnorePointer(
                  child: Container(
                    height: 1,
                    width: double.infinity,
                    color: SonePalette.border.withValues(alpha: 0.55),
                  ),
                ),
                RotatedBox(
                  quarterTurns: 3,
                  child: SliderTheme(
                    data: baseTheme.copyWith(
                      trackHeight: 4,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 7,
                        disabledThumbRadius: 6,
                      ),
                      overlayShape: const RoundSliderOverlayShape(
                        overlayRadius: 14,
                      ),
                      tickMarkShape: SliderTickMarkShape.noTickMark,
                      showValueIndicator: ShowValueIndicator.never,
                    ),
                    child: Slider(
                      key: sliderKey,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      value: value,
                      min: EqualizerPrefs.minDb,
                      max: EqualizerPrefs.maxDb,
                      divisions: 48,
                      onChanged: enabled ? onChanged : null,
                    ),
                  ),
                ),
              ],
            ),
          ),
          SizedBox(
            height: 18,
            child: Center(
              child: Text(
                label,
                style: SoneType.time.copyWith(
                  color: enabled ? SonePalette.muted : SonePalette.dim,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String _formatDb(double db) {
  if (db == 0) return '0.0';
  final fixed = db.toStringAsFixed(1);
  return db > 0 ? '+$fixed' : fixed;
}

final class _SavePresetDialog extends StatefulWidget {
  const _SavePresetDialog({required this.initialName});

  final String initialName;

  @override
  State<_SavePresetDialog> createState() => _SavePresetDialogState();
}

final class _SavePresetDialogState extends State<_SavePresetDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialName);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final trimmed = _controller.text.trim();
    if (trimmed.isNotEmpty) Navigator.pop(context, trimmed);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return AlertDialog(
      backgroundColor: SonePalette.surface,
      title: Text(l10n.equalizerSavePreset),
      content: TextField(
        key: const ValueKey('eq-preset-name-field'),
        controller: _controller,
        autofocus: true,
        maxLength: 32,
        decoration: InputDecoration(
          labelText: l10n.equalizerPresetName,
          hintText: l10n.equalizerPresetNameHint,
        ),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.cancelAction),
        ),
        FilledButton(
          key: const ValueKey('eq-preset-save-confirm'),
          onPressed: _submit,
          child: Text(l10n.saveAction),
        ),
      ],
    );
  }
}
