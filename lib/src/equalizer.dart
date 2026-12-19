import 'dart:convert';

bool _listEquals<T>(List<T> a, List<T> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Immutable equalizer curve preset (built-in or user-saved).
final class EqualizerPreset {
  EqualizerPreset({
    required this.id,
    required this.name,
    required List<double> bands,
    this.preampDb = 0.0,
    this.isCustom = false,
  }) : assert(bands.length == EqualizerPrefs.bandCount),
       bands = List<double>.unmodifiable([
         for (final gain in bands) EqualizerPrefs.normalizeDb(gain),
       ]);

  final String id;
  final String name;
  final List<double> bands;
  final double preampDb;
  final bool isCustom;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'preamp': preampDb,
    'bands': bands,
  };

  static EqualizerPreset? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final name = raw['name'];
    final rawBands = raw['bands'];
    if (id is! String ||
        id.isEmpty ||
        name is! String ||
        name.trim().isEmpty ||
        rawBands is! List ||
        rawBands.length != EqualizerPrefs.bandCount) {
      return null;
    }
    final bands = <double>[];
    for (final value in rawBands) {
      if (value is! num || !value.isFinite) return null;
      bands.add(EqualizerPrefs.normalizeDb(value.toDouble()));
    }
    final preampRaw = raw['preamp'];
    final preamp = preampRaw is num && preampRaw.isFinite
        ? EqualizerPrefs.normalizeDb(preampRaw.toDouble())
        : 0.0;
    return EqualizerPreset(
      id: id,
      name: name.trim(),
      bands: bands,
      preampDb: preamp,
      isCustom: true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is EqualizerPreset &&
      other.id == id &&
      other.name == name &&
      other.preampDb == preampDb &&
      other.isCustom == isCustom &&
      _listEquals(other.bands, bands);

  @override
  int get hashCode =>
      Object.hash(id, name, preampDb, isCustom, Object.hashAll(bands));
}

/// Persisted equalizer configuration, active curve, and user custom presets.
final class EqualizerPrefs {
  EqualizerPrefs({
    this.enabled = false,
    this.presetId = flatPresetId,
    double preampDb = 0.0,
    List<double>? bands,
    List<EqualizerPreset> customPresets = const [],
  }) : preampDb = normalizeDb(preampDb),
       bands = List<double>.unmodifiable(
         bands != null && bands.length == bandCount
             ? [for (final gain in bands) normalizeDb(gain)]
             : zeroBands,
       ),
       customPresets = List<EqualizerPreset>.unmodifiable(customPresets);

  static const int bandCount = 10;
  static const int fiveBandCount = 5;
  static const double minDb = -12.0;
  static const double maxDb = 12.0;
  static const String flatPresetId = 'flat';
  static const String bassPresetId = 'bass';
  static const String vocalPresetId = 'vocal';
  static const String rockPresetId = 'rock';
  static const String electronicPresetId = 'electronic';
  static const String softPresetId = 'soft';

  static const List<int> bandFrequencies = [
    31,
    62,
    125,
    250,
    500,
    1000,
    2000,
    4000,
    8000,
    16000,
  ];

  static const List<String> bandLabels = [
    '31',
    '62',
    '125',
    '250',
    '500',
    '1k',
    '2k',
    '4k',
    '8k',
    '16k',
  ];

  static const List<String> fiveBandLabels = [
    '60',
    '230',
    '910',
    '3.6k',
    '14k',
  ];

  static const List<double> zeroBands = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0];

  static final List<EqualizerPreset> builtInPresets = List.unmodifiable([
    EqualizerPreset(id: flatPresetId, name: 'Flat', bands: zeroBands),
    EqualizerPreset(
      id: bassPresetId,
      name: 'Bass Boost',
      preampDb: -2.5,
      bands: const [5.5, 4.5, 3.0, 1.0, 0.0, 0.0, 0.0, 0.5, 1.0, 1.0],
    ),
    EqualizerPreset(
      id: vocalPresetId,
      name: 'Vocal',
      preampDb: -1.5,
      bands: const [-2.0, -1.5, -0.5, 1.5, 3.5, 4.0, 3.0, 1.5, 0.0, -1.0],
    ),
    EqualizerPreset(
      id: rockPresetId,
      name: 'Rock',
      preampDb: -2.0,
      bands: const [4.0, 3.0, 1.5, -0.5, -1.5, -0.5, 1.5, 3.0, 3.5, 4.0],
    ),
    EqualizerPreset(
      id: electronicPresetId,
      name: 'Electronic',
      preampDb: -2.0,
      bands: const [4.5, 4.0, 1.5, 0.0, -1.5, 1.0, 0.5, 2.5, 4.0, 4.5],
    ),
    EqualizerPreset(
      id: softPresetId,
      name: 'Late Night',
      preampDb: 0.0,
      bands: const [2.0, 1.5, 0.5, 0.0, 0.0, -0.5, -1.0, -2.0, -2.5, -3.0],
    ),
  ]);

  final bool enabled;
  final String? presetId;
  final double preampDb;
  final List<double> bands;
  final List<EqualizerPreset> customPresets;

  static double normalizeDb(double value) {
    if (!value.isFinite) return 0.0;
    final clamped = value.clamp(minDb, maxDb).toDouble();
    final snapped = (clamped * 2).round() / 2.0;
    return snapped == 0 ? 0.0 : snapped;
  }

  double fiveBandValue(int group) {
    RangeError.checkValidIndex(group, fiveBandLabels, 'group');
    final avg = (bands[group * 2] + bands[group * 2 + 1]) / 2.0;
    return normalizeDb(avg);
  }

  EqualizerPreset? findPreset(String? id) {
    if (id == null) return null;
    for (final preset in builtInPresets) {
      if (preset.id == id) return preset;
    }
    for (final preset in customPresets) {
      if (preset.id == id) return preset;
    }
    return null;
  }

  EqualizerPrefs setEnabled(bool value) => EqualizerPrefs(
    enabled: value,
    presetId: presetId,
    preampDb: preampDb,
    bands: bands,
    customPresets: customPresets,
  );

  EqualizerPrefs withBand(int index, double db) {
    RangeError.checkValidIndex(index, bands, 'index');
    final next = List<double>.of(bands);
    next[index] = normalizeDb(db);
    return EqualizerPrefs(
      enabled: enabled,
      presetId: null,
      preampDb: preampDb,
      bands: next,
      customPresets: customPresets,
    );
  }

  EqualizerPrefs withFiveBand(int group, double db) {
    RangeError.checkValidIndex(group, fiveBandLabels, 'group');
    final normalized = normalizeDb(db);
    final next = List<double>.of(bands);
    next[group * 2] = normalized;
    next[group * 2 + 1] = normalized;
    return EqualizerPrefs(
      enabled: enabled,
      presetId: null,
      preampDb: preampDb,
      bands: next,
      customPresets: customPresets,
    );
  }

  EqualizerPrefs withPreamp(double db) => EqualizerPrefs(
    enabled: enabled,
    presetId: null,
    preampDb: normalizeDb(db),
    bands: bands,
    customPresets: customPresets,
  );

  EqualizerPrefs selectPreset(String id) {
    final preset = findPreset(id);
    if (preset == null) return this;
    return EqualizerPrefs(
      enabled: enabled,
      presetId: preset.id,
      preampDb: preset.preampDb,
      bands: preset.bands,
      customPresets: customPresets,
    );
  }

  EqualizerPrefs reset() => selectPreset(flatPresetId);

  EqualizerPrefs saveCustomPreset(String name, {String? id}) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return this;
    final existingIndex = customPresets.indexWhere(
      (p) => p.name.toLowerCase() == trimmed.toLowerCase(),
    );
    final nextId =
        id ??
        (existingIndex >= 0
            ? customPresets[existingIndex].id
            : 'custom:${DateTime.now().microsecondsSinceEpoch}');
    final preset = EqualizerPreset(
      id: nextId,
      name: trimmed,
      preampDb: preampDb,
      bands: bands,
      isCustom: true,
    );
    final nextPresets = List<EqualizerPreset>.of(customPresets);
    if (existingIndex >= 0) {
      nextPresets[existingIndex] = preset;
    } else {
      nextPresets.add(preset);
    }
    return EqualizerPrefs(
      enabled: enabled,
      presetId: nextId,
      preampDb: preampDb,
      bands: bands,
      customPresets: nextPresets,
    );
  }

  EqualizerPrefs deleteCustomPreset(String id) {
    final nextPresets = [
      for (final preset in customPresets)
        if (preset.id != id) preset,
    ];
    if (nextPresets.length == customPresets.length) return this;
    return EqualizerPrefs(
      enabled: enabled,
      presetId: presetId == id ? null : presetId,
      preampDb: preampDb,
      bands: bands,
      customPresets: nextPresets,
    );
  }

  /// Label assigned to band [index] in `libmpv`'s `af` filter chain.
  static String bandFilterLabel(int index) {
    RangeError.checkValidIndex(index, bandFrequencies, 'index');
    return 'eq$index';
  }

  /// Builds the `libmpv` `af` property value for this equalizer curve.
  ///
  /// Preamp is applied separately through `libmpv`'s native volume controls
  /// instead of FFmpeg's `volume` filter, because prebuilt Android and macOS
  /// `libavfilter` binaries only compile `equalizer` without `volume` or
  /// `aresample`.
  ///
  /// Returns an empty string when disabled; otherwise converts to planar
  /// 32-bit float via mpv's built-in `format=floatp` filter (so FFmpeg never
  /// needs `aresample` for packed codecs such as FLAC or WAV) and mounts ten
  /// individually labeled single-filter `lavfi` nodes so live band changes
  /// update gains in-place via `af-command <label> gain <dB> equalizer` across
  /// both FFmpeg 6.0 and 7+/9.0.
  String buildMpvFilter() {
    if (!enabled) return '';
    final filters = <String>[
      'format=floatp',
      for (var i = 0; i < bandCount; i++)
        '@${bandFilterLabel(i)}:lavfi=[equalizer=f=${bandFrequencies[i]}:t=q:w=1.41:g=${bands[i].toStringAsFixed(1)}]',
    ];
    return filters.join(',');
  }

  String encode() => jsonEncode({
    'enabled': enabled,
    'presetId': presetId,
    'preamp': preampDb,
    'bands': bands,
    'customPresets': [for (final preset in customPresets) preset.toJson()],
  });

  static EqualizerPrefs decode(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return EqualizerPrefs();
      final enabled = decoded['enabled'] == true;
      final rawPresetId = decoded['presetId'];
      final preampRaw = decoded['preamp'];
      final preamp = preampRaw is num && preampRaw.isFinite
          ? normalizeDb(preampRaw.toDouble())
          : 0.0;

      final bands = <double>[];
      final rawBands = decoded['bands'];
      if (rawBands is List && rawBands.length == bandCount) {
        var valid = true;
        for (final entry in rawBands) {
          if (entry is! num || !entry.isFinite) {
            valid = false;
            break;
          }
          bands.add(normalizeDb(entry.toDouble()));
        }
        if (!valid) bands.clear();
      }

      final custom = <EqualizerPreset>[];
      final rawCustom = decoded['customPresets'];
      if (rawCustom is List) {
        for (final item in rawCustom) {
          final parsed = EqualizerPreset.fromJson(item);
          if (parsed != null) custom.add(parsed);
        }
      }

      final prefs = EqualizerPrefs(
        enabled: enabled,
        presetId: rawPresetId is String ? rawPresetId : null,
        preampDb: preamp,
        bands: bands.length == bandCount ? bands : null,
        customPresets: custom,
      );
      // Clear dangling presetId if custom preset was removed.
      if (prefs.presetId != null && prefs.findPreset(prefs.presetId) == null) {
        return EqualizerPrefs(
          enabled: prefs.enabled,
          presetId: null,
          preampDb: prefs.preampDb,
          bands: prefs.bands,
          customPresets: prefs.customPresets,
        );
      }
      return prefs;
    } on FormatException {
      return EqualizerPrefs();
    }
  }

  @override
  bool operator ==(Object other) =>
      other is EqualizerPrefs &&
      other.enabled == enabled &&
      other.presetId == presetId &&
      other.preampDb == preampDb &&
      _listEquals(other.bands, bands) &&
      _listEquals(other.customPresets, customPresets);

  @override
  int get hashCode => Object.hash(
    enabled,
    presetId,
    preampDb,
    Object.hashAll(bands),
    Object.hashAll(customPresets),
  );
}
