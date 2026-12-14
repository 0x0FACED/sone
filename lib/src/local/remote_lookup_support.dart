import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

typedef RemoteHttpGet =
    Future<({int statusCode, Uint8List body})?> Function(Uri uri);

/// Shared HTTP client wrapper for metadata-driven remote lookups.
final class RemoteLookupHttp {
  RemoteLookupHttp({
    this.userAgent = 'Sone/1.5.0 (https://github.com/0x0FACED/sone)',
    this.accept = 'application/json',
    this.maxBytes = 5 * 1024 * 1024,
  });

  final String userAgent;
  final String accept;
  final int maxBytes;

  HttpClient? _client;
  bool _disposed = false;

  Future<({int statusCode, Uint8List body})?> get(Uri uri) async {
    if (_disposed) return null;
    final client = _client ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 4)
      ..idleTimeout = const Duration(seconds: 10);
    try {
      final request = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 4));
      request.headers.set(HttpHeaders.userAgentHeader, userAgent);
      request.headers.set(HttpHeaders.acceptHeader, accept);
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(const Duration(seconds: 5))) {
        if (builder.length + chunk.length > maxBytes) {
          return null;
        }
        builder.add(chunk);
      }
      return (statusCode: response.statusCode, body: builder.takeBytes());
    } on Object {
      return null;
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _client?.close(force: true);
    _client = null;
  }
}

final _audioExtPattern = RegExp(
  r'\.(mp3|flac|wav|m4a|aac|ogg|opus)$',
  caseSensitive: false,
);
final _trackPrefixPattern = RegExp(r'^\d{1,3}[\s._-]+');
final _duplicateSuffixPattern = RegExp(r'\s*\(\d+\)\s*$');
final _bracketNoisePattern = RegExp(
  r'[\[(](official\s*(video|audio|music\s*video|lyric\s*video)?|lyrics?|audio|hd|hq|320\s*kbps|flac|original\s*mix|radio\s*edit|explicit|remastered(\s*\d{4})?)[\])]',
  caseSensitive: false,
);
final _featPattern = RegExp(
  r'\s+[\[(]?(feat\.?|ft\.?|featuring)\s+[^)\]]+[\])]?',
  caseSensitive: false,
);
final _whitespacePattern = RegExp(r'\s+');
final _nonWordPattern = RegExp(r'[^\p{L}\p{N}\s]+', unicode: true);

bool isPlaceholderTitle(String lower) =>
    lower.isEmpty ||
    lower == 'untitled' ||
    lower == 'untitled track' ||
    lower == 'трек без названия' ||
    lower == 'track';

bool isPlaceholderArtist(String lower) =>
    lower.isEmpty ||
    lower == 'unknown' ||
    lower == 'unknown artist' ||
    lower == 'неизвестный исполнитель' ||
    lower == 'various artists';

bool isPlaceholderAlbum(String lower) =>
    lower.isEmpty ||
    lower == 'no album' ||
    lower == 'unknown album' ||
    lower == 'без альбома';

({String title, String artist}) splitCommaMetadata({
  required String title,
  required String artist,
}) {
  if (artist.trim().isNotEmpty) return (title: title, artist: artist);
  final comma = title.indexOf(',');
  if (comma > 0 &&
      comma + 1 < title.length &&
      title.indexOf(',', comma + 1) < 0) {
    final left = title.substring(0, comma).trim();
    final right = title.substring(comma + 1).trim();
    if (left.isNotEmpty && right.isNotEmpty) {
      return (title: right, artist: left);
    }
  }
  return (title: title, artist: artist);
}

String cleanRemoteTerm(
  String raw, {
  required bool Function(String) isPlaceholder,
}) {
  var value = raw.trim();
  if (value.isEmpty) return '';
  value = value.replaceAll(_audioExtPattern, '');
  value = value.replaceAll(_duplicateSuffixPattern, '');
  value = value.replaceAll(_bracketNoisePattern, ' ');
  value = value.replaceAll(_featPattern, ' ');
  value = value.replaceAll(_trackPrefixPattern, '');
  value = value.replaceAll(_whitespacePattern, ' ').trim();
  if (isPlaceholder(value.toLowerCase())) return '';
  return value;
}

String normalizeRemoteKeyPart(String cleaned) => cleaned
    .toLowerCase()
    .replaceAll(_nonWordPattern, ' ')
    .replaceAll(_whitespacePattern, ' ')
    .trim();

int scoreRemoteCandidate({
  required String wantedArtist,
  required String wantedTitle,
  required String wantedAlbum,
  required String gotArtist,
  required String gotTitle,
  required String gotAlbum,
}) {
  final wa = normalizeRemoteKeyPart(wantedArtist);
  final wt = normalizeRemoteKeyPart(wantedTitle);
  final wal = normalizeRemoteKeyPart(wantedAlbum);
  final ga = normalizeRemoteKeyPart(gotArtist);
  final gt = normalizeRemoteKeyPart(gotTitle);
  final gal = normalizeRemoteKeyPart(gotAlbum);

  var score = 0;
  if (wa.isNotEmpty && ga.isNotEmpty) {
    if (ga == wa) {
      score += 4;
    } else if (ga.contains(wa) || wa.contains(ga)) {
      score += 2;
    } else {
      return 0;
    }
  }
  if (wal.isNotEmpty && gal.isNotEmpty) {
    if (gal == wal) {
      score += 4;
    } else if (gal.contains(wal) || wal.contains(gal)) {
      score += 2;
    }
  }
  if (wt.isNotEmpty && gt.isNotEmpty) {
    if (gt == wt) {
      score += 4;
    } else if (gt.contains(wt) || wt.contains(gt)) {
      score += 2;
    }
  }
  if (score == 0 && wa.isEmpty && wt.isEmpty && wal.isEmpty) return 0;
  return score == 0 ? 1 : score;
}

String fnv1a64Hex(String input) {
  var hash = 0xcbf29ce484222325;
  for (final byte in utf8.encode(input)) {
    hash ^= byte;
    hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
  }
  return hash.toRadixString(16).padLeft(16, '0');
}
