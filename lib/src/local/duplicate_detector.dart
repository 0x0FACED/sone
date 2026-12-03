import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../library.dart';

enum DuplicateDecision { hidden, keep }

@immutable
final class DuplicateCandidate {
  const DuplicateCandidate({
    required this.path,
    required this.track,
    required this.size,
    required this.mtimeMs,
    required this.audioSig,
  });

  final String path;
  final Track track;
  final int size;
  final int mtimeMs;
  final String audioSig;
}

@immutable
final class DuplicateGroup {
  const DuplicateGroup({
    required this.groupKey,
    required this.candidates,
    required this.recommendedKeepPath,
  });

  final String groupKey;
  final List<DuplicateCandidate> candidates;
  final String recommendedKeepPath;
}

@immutable
final class DuplicateAnalysisResult {
  const DuplicateAnalysisResult({
    required this.autoHiddenPaths,
    required this.pendingGroups,
  });

  final Set<String> autoHiddenPaths;
  final List<DuplicateGroup> pendingGroups;
}

/// Computes a fast audio-payload signature that skips leading ID3v2 tags and
/// trailing ID3v1 tags so identical audio files copied with different tags or
/// filenames match reliably.
Future<String> computeAudioContentSignature(String path) async {
  final file = File(path);
  RandomAccessFile? handle;
  try {
    final totalLength = await file.length();
    if (totalLength < 256) return '';
    handle = await file.open();
    final header = await _readBytes(handle, 0, math.min(10, totalLength));
    var audioStart = 0;
    if (header.length == 10 &&
        header[0] == 0x49 &&
        header[1] == 0x44 &&
        header[2] == 0x33) {
      final tagSize =
          ((header[6] & 0x7F) << 21) |
          ((header[7] & 0x7F) << 14) |
          ((header[8] & 0x7F) << 7) |
          (header[9] & 0x7F);
      final afterTag = 10 + tagSize;
      if (afterTag < totalLength - 128) {
        audioStart = afterTag;
      }
    }

    var audioEnd = totalLength;
    if (audioEnd - audioStart > 128) {
      final tailTag = await _readBytes(handle, totalLength - 128, 3);
      if (tailTag.length == 3 &&
          tailTag[0] == 0x54 &&
          tailTag[1] == 0x41 &&
          tailTag[2] == 0x47) {
        audioEnd -= 128;
      }
    }

    final payloadLength = audioEnd - audioStart;
    if (payloadLength <= 128) return '';

    const sampleBytes = 65536;
    final headLen = math.min(sampleBytes, payloadLength);
    final head = await _readBytes(handle, audioStart, headLen);
    var tail = const <int>[];
    if (payloadLength > sampleBytes) {
      final tailOffset = audioEnd - sampleBytes;
      tail = await _readBytes(handle, tailOffset, sampleBytes);
    }

    var h1 = 0xCBF29CE484222325;
    var h2 = 0x100000001B3;
    for (final byte in head) {
      h1 ^= byte;
      h1 = (h1 * 0x100000001B3) & 0x1FFFFFFFFFFFFF;
      h2 = ((h2 * 33) ^ byte) & 0x1FFFFFFFFFFFFF;
    }
    for (final byte in tail) {
      h1 ^= byte;
      h1 = (h1 * 0x100000001B3) & 0x1FFFFFFFFFFFFF;
      h2 = ((h2 * 33) ^ byte) & 0x1FFFFFFFFFFFFF;
    }
    return '$payloadLength:${h1.toRadixString(16)}:${h2.toRadixString(16)}';
  } on FileSystemException {
    return '';
  } finally {
    await handle?.close();
  }
}

Future<List<int>> _readBytes(
  RandomAccessFile handle,
  int offset,
  int length,
) async {
  await handle.setPosition(offset);
  return handle.read(length);
}

/// Identifies exact byte copies (auto-hidden) and probable semantic duplicates
/// while preserving distinct remixes, mashups, live, slowed, or edit versions.
DuplicateAnalysisResult analyzeLibraryDuplicates({
  required List<DuplicateCandidate> candidates,
  required Map<String, DuplicateDecision> decisions,
}) {
  final autoHidden = <String>{};
  final byAudioSig = <String, List<DuplicateCandidate>>{};

  for (final item in candidates) {
    if (decisions[item.path] == DuplicateDecision.hidden) continue;
    if (item.audioSig.isNotEmpty) {
      (byAudioSig[item.audioSig] ??= <DuplicateCandidate>[]).add(item);
    }
  }

  for (final entry in byAudioSig.entries) {
    final group = entry.value;
    if (group.length < 2) continue;
    // Skip auto-hiding if user explicitly decided on items in this group.
    final hasExplicitDecision = group.any(
      (item) => decisions[item.path] == DuplicateDecision.keep,
    );
    if (hasExplicitDecision) continue;
    final canonical = _pickCanonical(group);
    for (final item in group) {
      if (item.path != canonical.path) {
        autoHidden.add(item.path);
      }
    }
  }

  final bySemanticKey = <String, List<DuplicateCandidate>>{};
  for (final item in candidates) {
    if (autoHidden.contains(item.path)) continue;
    if (decisions[item.path] == DuplicateDecision.hidden) continue;
    final semanticKey = buildSemanticDuplicateKey(item.track, item.path);
    if (semanticKey == null) continue;
    (bySemanticKey[semanticKey] ??= <DuplicateCandidate>[]).add(item);
  }

  final pendingGroups = <DuplicateGroup>[];
  for (final entry in bySemanticKey.entries) {
    final group = entry.value;
    if (group.length < 2) continue;

    // Cluster by duration proximity (<= 3s) when durations are known, so
    // radically different cuts/versions don't get merged together.
    final clusters = _clusterByDuration(group);
    for (var i = 0; i < clusters.length; i++) {
      final cluster = clusters[i];
      if (cluster.length < 2) continue;
      if (cluster.every(
        (item) => decisions[item.path] == DuplicateDecision.keep,
      )) {
        continue;
      }

      // If sizes match and filenames only differ by copy suffix (1)/(2), treat as exact copy.
      final canonical = _pickCanonical(cluster);
      final allSameSizeCopyNames = cluster.every(
        (item) =>
            item.size == canonical.size &&
            _stripCopySuffix(_basenameWithoutExtension(item.path)) ==
                _stripCopySuffix(_basenameWithoutExtension(canonical.path)),
      );
      if (allSameSizeCopyNames &&
          !cluster.any(
            (item) => decisions[item.path] == DuplicateDecision.keep,
          )) {
        for (final item in cluster) {
          if (item.path != canonical.path) {
            autoHidden.add(item.path);
          }
        }
        continue;
      }

      pendingGroups.add(
        DuplicateGroup(
          groupKey: clusters.length == 1 ? entry.key : '${entry.key}#$i',
          candidates: List.unmodifiable(cluster),
          recommendedKeepPath: canonical.path,
        ),
      );
    }
  }

  return DuplicateAnalysisResult(
    autoHiddenPaths: autoHidden,
    pendingGroups: List.unmodifiable(pendingGroups),
  );
}

List<List<DuplicateCandidate>> _clusterByDuration(
  List<DuplicateCandidate> group,
) {
  if (group.first.track.duration.inMilliseconds <= 0) return [group];
  const toleranceMs = 3000;
  const bucketWidth = toleranceMs + 1;
  final clusters = <List<DuplicateCandidate>>[];
  // Anchors in the same bucket would have matched and cannot coexist.
  final anchors = <int, ({int ms, int cluster})>{};
  for (final item in group) {
    final itemMs = item.track.duration.inMilliseconds;
    if (itemMs <= 0) {
      clusters.first.add(item);
      continue;
    }
    final bucket = itemMs ~/ bucketWidth;
    var match = clusters.length;
    for (var i = bucket - 1; i <= bucket + 1; i++) {
      final anchor = anchors[i];
      if (anchor != null &&
          anchor.cluster < match &&
          (anchor.ms - itemMs).abs() <= toleranceMs) {
        match = anchor.cluster;
      }
    }
    if (match < clusters.length) {
      clusters[match].add(item);
    } else {
      anchors[bucket] = (ms: itemMs, cluster: match);
      clusters.add([item]);
    }
  }
  return clusters;
}

DuplicateCandidate _pickCanonical(List<DuplicateCandidate> group) {
  final sorted = List<DuplicateCandidate>.of(group)
    ..sort((a, b) {
      final aCopy = _hasCopySuffix(_basenameWithoutExtension(a.path));
      final bCopy = _hasCopySuffix(_basenameWithoutExtension(b.path));
      if (aCopy != bCopy) return aCopy ? 1 : -1;
      if (a.size != b.size) return b.size.compareTo(a.size);
      if (a.mtimeMs != b.mtimeMs) return a.mtimeMs.compareTo(b.mtimeMs);
      return a.path.compareTo(b.path);
    });
  return sorted.first;
}

final _audioExtPattern = RegExp(
  r'\.(mp3|flac|m4a|ogg|opus|wav|aac)$',
  caseSensitive: false,
);
final _copySuffixPattern = RegExp(
  r'(\s*[\(\[]\s*(?:copy|\d{1,2})\s*[\)\]]|\s*[-_]\s*(?:copy|копия))$',
  caseSensitive: false,
);
final _noiseBracketPattern = RegExp(
  r'[\(\[]\s*(?:official\s*(?:audio|video|lyric\s*video)?|lyrics?|audio|hd|hq|320\s*kbps|128\s*kbps|explicit|clean)\s*[\)\]]',
  caseSensitive: false,
);
final _versionBracketPattern = RegExp(r'[\(\[]([^\)\]]+)[\)\]]');
final _versionKeywords = RegExp(
  r'\b(remix|rmx|mix|mashup|edit|vip|bootleg|flip|rework|slowed|reverb|nightcore|sped\s*up|speed\s*up|8d|live|acoustic|unplugged|instrumental|karaoke|acapella|demo|extended|radio|club|dub|cover|remaster(?:ed)?|version|ремикс|мэшап|кавер|акустика)\b',
  caseSensitive: false,
);
final _punctuationPattern = RegExp(r'[^\p{L}\p{N}\s]+', unicode: true);
final _spacePattern = RegExp(r'\s+');

/// Builds a semantic key `(artist, baseTitle, versionTag)` that treats copy
/// suffixes like `(1)` as the same recording while keeping remix/mashup/version
/// tags distinct.
String? buildSemanticDuplicateKey(Track track, String path) {
  var artist = track.artist.trim();
  var title = track.title.trim();
  if (title.isEmpty) {
    title = _basenameWithoutExtension(path);
  }
  if (artist.isEmpty) {
    final comma = title.indexOf(',');
    if (comma > 0 &&
        comma + 1 < title.length &&
        title.indexOf(',', comma + 1) < 0) {
      artist = title.substring(0, comma).trim();
      title = title.substring(comma + 1).trim();
    }
  }

  title = title.replaceAll(_audioExtPattern, '').trim();
  title = _stripCopySuffix(title);
  title = title.replaceAll(_noiseBracketPattern, ' ').trim();

  final versionTokens = <String>[];
  title = title.replaceAllMapped(_versionBracketPattern, (match) {
    final inner = match.group(1)?.trim() ?? '';
    if (_versionKeywords.hasMatch(inner)) {
      versionTokens.add(_normalizeWords(inner));
    }
    return ' ';
  });

  // Also check trailing hyphenated version suffixes like "Song - Live" / "Song - Artist Remix".
  final dash = title.lastIndexOf(' - ');
  if (dash > 0 && dash + 3 < title.length) {
    final tail = title.substring(dash + 3).trim();
    if (_versionKeywords.hasMatch(tail)) {
      versionTokens.add(_normalizeWords(tail));
      title = title.substring(0, dash).trim();
    }
  }

  final normArtist = _normalizeWords(artist);
  final normTitle = _normalizeWords(title);
  if (normTitle.isEmpty) return null;
  final normVersion =
      versionTokens.where((token) => token.isNotEmpty).toList(growable: false)
        ..sort();
  return '$normArtist\u0000$normTitle\u0000${normVersion.join('|')}';
}

String _basenameWithoutExtension(String path) {
  final slash = math.max(path.lastIndexOf('/'), path.lastIndexOf('\\'));
  final base = slash >= 0 ? path.substring(slash + 1) : path;
  return base.replaceAll(_audioExtPattern, '');
}

bool _hasCopySuffix(String value) => _copySuffixPattern.hasMatch(value.trim());

String _stripCopySuffix(String value) {
  var current = value.trim();
  while (true) {
    final next = current.replaceFirst(_copySuffixPattern, '').trim();
    if (next == current) return next;
    current = next;
  }
}

String _normalizeWords(String input) => input
    .toLowerCase()
    .replaceAll(_punctuationPattern, ' ')
    .replaceAll(_spacePattern, ' ')
    .trim();
