import 'package:flutter/foundation.dart';

/// Origin of resolved lyrics content.
enum LyricsSource { sidecar, lrclib, demo }

/// Loading lifecycle for the active track's lyrics.
enum LyricsLoadStatus {
  idle,
  loading,
  loaded,
  notFound,
  networkDisabled,
  error,
}

/// One timestamped line inside synchronized LRC lyrics.
@immutable
final class LrcLine {
  const LrcLine({required this.timestamp, required this.text});

  final Duration timestamp;
  final String text;

  bool get isPause => text.isEmpty;

  @override
  bool operator ==(Object other) =>
      other is LrcLine && other.timestamp == timestamp && other.text == text;

  @override
  int get hashCode => Object.hash(timestamp, text);
}

/// Parsed lyrics payload supporting both line-synced karaoke and plain text.
@immutable
final class TrackLyrics {
  const TrackLyrics({
    required this.syncedLines,
    required this.plainText,
    required this.source,
    this.isInstrumental = false,
  });

  final List<LrcLine> syncedLines;
  final String plainText;
  final LyricsSource source;
  final bool isInstrumental;

  bool get isSynced => syncedLines.isNotEmpty;

  bool get hasText => isSynced || plainText.trim().isNotEmpty;

  /// Returns the index of the active line at [position], or `-1` before line 0
  /// or when the lyrics have no synced timestamps.
  int activeLineIndex(Duration position) {
    if (syncedLines.isEmpty) return -1;
    if (position < syncedLines.first.timestamp) return -1;
    var low = 0;
    var high = syncedLines.length - 1;
    var best = -1;
    while (low <= high) {
      final mid = (low + high) >> 1;
      if (syncedLines[mid].timestamp <= position) {
        best = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return best;
  }

  @override
  bool operator ==(Object other) =>
      other is TrackLyrics &&
      other.source == source &&
      other.isInstrumental == isInstrumental &&
      other.plainText == plainText &&
      listEquals(other.syncedLines, syncedLines);

  @override
  int get hashCode => Object.hash(
    source,
    isInstrumental,
    plainText,
    Object.hashAll(syncedLines),
  );
}

/// Outcome of a lyrics resolution attempt for UI presentation.
enum LyricsOutcomeStatus { found, notFound, transientError }

/// Result wrapper returned by [LyricsResolver.resolveLyrics].
@immutable
final class LyricsLookupResult {
  const LyricsLookupResult.found(this.lyrics)
    : status = LyricsOutcomeStatus.found;

  const LyricsLookupResult.notFound()
    : lyrics = null,
      status = LyricsOutcomeStatus.notFound;

  const LyricsLookupResult.transientError()
    : lyrics = null,
      status = LyricsOutcomeStatus.transientError;

  final TrackLyrics? lyrics;
  final LyricsOutcomeStatus status;
}

/// Snapshot of lyrics state for the currently playing track.
@immutable
final class LyricsViewState {
  const LyricsViewState({
    this.trackKey,
    this.status = LyricsLoadStatus.idle,
    this.lyrics,
  });

  final String? trackKey;
  final LyricsLoadStatus status;
  final TrackLyrics? lyrics;

  @override
  bool operator ==(Object other) =>
      other is LyricsViewState &&
      other.trackKey == trackKey &&
      other.status == status &&
      other.lyrics == lyrics;

  @override
  int get hashCode => Object.hash(trackKey, status, lyrics);
}

/// Abstract lookup contract consumed outside widget/data coupling.
abstract interface class LyricsResolver implements Listenable {
  bool get remoteLyricsEnabled;

  Future<LyricsLookupResult> resolveLyrics({
    required String title,
    required String artist,
    required String album,
    required Duration duration,
    String? localPath,
    bool forceRefresh = false,
    bool Function()? isCancelled,
  });
}

final _leadingTimestampPattern = RegExp(
  r'^\[(?:(\d{1,2}):)?(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]',
);
final _inlineWordTagPattern = RegExp(
  r'<\s*(?:\d{1,2}:)?\d{1,2}:\d{2}(?:[.:]\d{1,3})?\s*>',
);
final _offsetTagPattern = RegExp(
  r'^\[offset\s*:\s*([+-]?\d+)\s*\]$',
  caseSensitive: false,
);
final _metadataTagPattern = RegExp(r'^\[[a-zA-Z][a-zA-Z0-9_-]*\s*:[^\]]*\]$');

/// Parses LRC text (with optional [plainFallback]) into a normalized [TrackLyrics].
///
/// Handles `[mm:ss.xx]`, `[mm:ss.xxx]`, `[hh:mm:ss.xx]`, `[mm:ss]`, multiple
/// timestamps per line, inline enhanced `<mm:ss.xx>` karaoke tags, and the
/// `[offset:+/-ms]` header tag (`+` shifts lines earlier).
TrackLyrics? parseLrc(
  String raw, {
  LyricsSource source = LyricsSource.lrclib,
  String? plainFallback,
  bool isInstrumental = false,
}) {
  final normalized = raw
      .replaceFirst('\uFEFF', '')
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n');
  final lines = normalized.split('\n');

  var offsetMs = 0;
  final rawParsed = <LrcLine>[];
  final nonTagLines = <String>[];

  for (final rawLine in lines) {
    final trimmed = rawLine.trim();
    if (trimmed.isEmpty) {
      nonTagLines.add('');
      continue;
    }

    final offsetMatch = _offsetTagPattern.firstMatch(trimmed);
    if (offsetMatch != null) {
      offsetMs = int.tryParse(offsetMatch.group(1)!) ?? offsetMs;
      continue;
    }

    var cursor = trimmed;
    final timestamps = <Duration>[];
    while (true) {
      final tsMatch = _leadingTimestampPattern.firstMatch(cursor);
      if (tsMatch == null) break;
      final parsedTs = _parseTimestampMatch(tsMatch);
      if (parsedTs != null) {
        timestamps.add(parsedTs);
      }
      cursor = cursor.substring(tsMatch.end).trimLeft();
    }

    if (timestamps.isNotEmpty) {
      final text = cursor.replaceAll(_inlineWordTagPattern, '').trim();
      for (final ts in timestamps) {
        rawParsed.add(LrcLine(timestamp: ts, text: text));
      }
      continue;
    }

    if (_metadataTagPattern.hasMatch(trimmed)) {
      continue;
    }

    final cleanPlain = trimmed.replaceAll(_inlineWordTagPattern, '').trim();
    if (cleanPlain.isNotEmpty) {
      nonTagLines.add(cleanPlain);
    }
  }

  final adjusted = rawParsed.isEmpty
      ? const <LrcLine>[]
      : _normalizeSyncedLines(rawParsed, offsetMs: offsetMs);

  final fallback = (plainFallback ?? '').trim();
  final resolvedPlain = fallback.isNotEmpty
      ? fallback.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trim()
      : adjusted.isNotEmpty
      ? [
          for (final line in adjusted)
            if (line.text.isNotEmpty) line.text,
        ].join('\n')
      : nonTagLines.join('\n').trim();

  if (adjusted.isEmpty && resolvedPlain.isEmpty && !isInstrumental) {
    return null;
  }

  return TrackLyrics(
    syncedLines: adjusted,
    plainText: resolvedPlain,
    source: source,
    isInstrumental: isInstrumental && adjusted.isEmpty && resolvedPlain.isEmpty,
  );
}

/// Builds [TrackLyrics] from separated LRCLIB/cached fields.
TrackLyrics? combineTrackLyrics({
  String? syncedLrc,
  String? plainLyrics,
  bool isInstrumental = false,
  LyricsSource source = LyricsSource.lrclib,
}) {
  final syncedRaw = syncedLrc?.trim() ?? '';
  final plainRaw = plainLyrics?.trim() ?? '';
  if (syncedRaw.isNotEmpty) {
    return parseLrc(
      syncedRaw,
      source: source,
      plainFallback: plainRaw.isEmpty ? null : plainRaw,
      isInstrumental: isInstrumental,
    );
  }
  if (plainRaw.isNotEmpty) {
    return parseLrc(
      '',
      source: source,
      plainFallback: plainRaw,
      isInstrumental: isInstrumental,
    );
  }
  if (isInstrumental) {
    return TrackLyrics(
      syncedLines: const [],
      plainText: '',
      source: source,
      isInstrumental: true,
    );
  }
  return null;
}

Duration? _parseTimestampMatch(RegExpMatch match) {
  final first = match.group(1);
  final second = match.group(2);
  final third = match.group(3);
  final fraction = match.group(4);
  if (second == null || third == null) return null;

  final int hours;
  final int minutes;
  final int seconds;
  if (first != null) {
    hours = int.tryParse(first) ?? 0;
    minutes = int.tryParse(second) ?? 0;
    seconds = int.tryParse(third) ?? 0;
  } else {
    hours = 0;
    minutes = int.tryParse(second) ?? 0;
    seconds = int.tryParse(third) ?? 0;
  }

  var millis = 0;
  if (fraction != null && fraction.isNotEmpty) {
    final padded = fraction.padRight(3, '0').substring(0, 3);
    millis = int.tryParse(padded) ?? 0;
  }

  return Duration(
    hours: hours,
    minutes: minutes,
    seconds: seconds,
    milliseconds: millis,
  );
}

List<LrcLine> _normalizeSyncedLines(
  List<LrcLine> raw, {
  required int offsetMs,
}) {
  final shifted = <({int index, LrcLine line})>[];
  for (var i = 0; i < raw.length; i++) {
    final entry = raw[i];
    final shiftedMs = entry.timestamp.inMilliseconds - offsetMs;
    shifted.add((
      index: i,
      line: LrcLine(
        timestamp: Duration(milliseconds: shiftedMs < 0 ? 0 : shiftedMs),
        text: entry.text,
      ),
    ));
  }
  shifted.sort((a, b) {
    final cmp = a.line.timestamp.compareTo(b.line.timestamp);
    return cmp != 0 ? cmp : a.index.compareTo(b.index);
  });

  // Drop leading/trailing instrumental pauses and collapse consecutive pauses.
  final firstText = shifted.indexWhere((e) => e.line.text.isNotEmpty);
  if (firstText < 0) return const [];
  final lastText = shifted.lastIndexWhere((e) => e.line.text.isNotEmpty);

  final out = <LrcLine>[];
  for (var i = firstText; i <= lastText; i++) {
    final line = shifted[i].line;
    if (line.text.isEmpty && out.isNotEmpty && out.last.text.isEmpty) {
      continue;
    }
    out.add(line);
  }
  return List.unmodifiable(out);
}

/// Deterministic built-in karaoke lyrics for demo showcase tracks.
TrackLyrics? demoTrackLyrics({required String title, required String artist}) {
  final key = '${title.trim().toLowerCase()}|${artist.trim().toLowerCase()}';
  final raw = _demoLrcByTrack[key];
  if (raw != null) {
    return parseLrc(raw, source: LyricsSource.demo);
  }
  return parseLrc(_defaultDemoLrc, source: LyricsSource.demo);
}

const _demoLrcByTrack = <String, String>{
  'low tide|harbor lines': '''
[00:12.00]Salt on the wooden pier at dusk
[00:18.40]Ferris light fading over gray waves
[00:25.10]We left our coats beside the ferry rail
[00:32.00]Counting slow bells from the outer bay
[00:40.20]
[00:48.50]Hold the line when the water pulls away
[00:55.80]Quiet harbors keep what daylight throws away
[01:03.40]Lanterns drifting on the narrow channel stone
[01:11.00]Every echo finds a steady pulse of its own
[01:20.00]
[01:28.20]Low tide settles under timber and brass
[01:35.00]Watching distant tankers slip across the glass
[01:42.30]Nothing hurries when the evening turns to slate
[01:49.80]Only tidewater marking time beyond the gate
[01:58.00]
[02:06.40]Hold the line when the water pulls away
[02:14.20]Quiet harbors keep what daylight throws away
[02:22.00]Cold radio humming down the empty pier
[02:30.50]We wait for morning where the breakwaters clear
''',
  'midnight signals|neon coast': '''
[00:09.00]Streetlamps humming down the empty avenue
[00:16.50]Amber reflections turning asphalt into blue
[00:24.20]Static clears along the second radio band
[00:32.00]Miles of shoreline curving past the overpass
[00:41.00]Midnight signals carry voices through the rain
[00:49.50]Catch the rhythm before it slips away again
[00:58.00]Every tower blinking softly to the sea
[01:06.50]Guiding late-night travelers where they want to be
''',
  'последний свет над заливом|harbor lines': '''
[00:10.50]Тонкий свет ложится на мокрый гранит
[00:18.00]Вечерний ветер тихо мачты шевелит
[00:26.00]Огни причала растворяются в воде
[00:34.50]Мы слышим эхо на пустой набережной
[00:43.00]Последний луч скользит над линией воды
[00:51.00]Стирая тени и вчерашние следы
[00:59.50]Среди волны и гула дальних кораблей
[01:08.00]Мелодия звучит спокойней и ясней
''',
};

const _defaultDemoLrc = '''
[00:08.00]Soft static warms the quiet room at night
[00:15.50]Analog needles swaying toward the amber light
[00:23.00]Every measure settles into steady time
[00:31.00]Simple melodies along a painted line
[00:39.50]Let the chorus carry through the open door
[00:47.50]Notes returning clear as they had played before
''';
