import 'artist_parser.dart';

final class Track {
  const Track({
    required this.chatId,
    required this.messageId,
    required this.title,
    required this.artist,
    required this.duration,
    this.album = '',
    this.albumArtist = '',
    this.artists = const [],
    this.localPath,
    this.sourceKey,
  });

  final int chatId;
  final int messageId;
  final String title;
  final String artist;
  final Duration duration;
  final String album;
  final String albumArtist;
  final List<String> artists;
  final String? localPath;
  final String? sourceKey;

  bool get isLocal => localPath != null;

  /// Stable identity across both local files and Telegram messages.
  Object get identity => localPath ?? (chatId, messageId);

  List<String> get effectiveArtists =>
      parseTrackArtists(artist, title: title, explicitArtists: artists);

  String get effectiveAlbumArtist {
    final explicit = albumArtist.trim();
    if (explicit.isNotEmpty) return explicit;
    final resolved = effectiveArtists;
    return resolved.isNotEmpty ? resolved.first : artist.trim();
  }
}

final class SourceChat {
  const SourceChat(this.id, this.title, {this.isSavedMessages = false});

  final int id;
  final String title;
  final bool isSavedMessages;
}

final _unsafeFileNameChars = RegExp(r'[\\/:*?"<>|\x00-\x1F]');
final _multiWhitespace = RegExp(r'\s+');
final _windowsReservedNames = RegExp(
  r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$',
  caseSensitive: false,
);

/// Builds a sanitized, human-readable audio filename (e.g. `Artist - Title.mp3`)
/// safe for Linux, macOS, Windows, and Android filesystems.
String buildReadableAudioFileName({
  required String extension,
  String? title,
  String? artist,
  String fallbackStem = 'track',
}) {
  final cleanTitle = (title ?? '').trim();
  final cleanArtist = (artist ?? '').trim();
  final rawStem = cleanArtist.isNotEmpty && cleanTitle.isNotEmpty
      ? '$cleanArtist - $cleanTitle'
      : cleanTitle.isNotEmpty
      ? cleanTitle
      : cleanArtist.isNotEmpty
      ? cleanArtist
      : fallbackStem;
  var stem = rawStem
      .replaceAll(_unsafeFileNameChars, '_')
      .replaceAll(_multiWhitespace, ' ')
      .trim();
  while (stem.startsWith('.')) {
    stem = stem.substring(1).trimLeft();
  }
  while (stem.endsWith('.') || stem.endsWith(' ')) {
    stem = stem.substring(0, stem.length - 1);
  }
  if (stem.isEmpty || stem == '.' || stem == '..') {
    stem = 'track';
  } else if (_windowsReservedNames.hasMatch(stem)) {
    stem = '${stem}_';
  }
  if (stem.length > 120) {
    stem = stem.substring(0, 120).trimRight();
    while (stem.endsWith('.')) {
      stem = stem.substring(0, stem.length - 1);
    }
    if (stem.isEmpty) stem = 'track';
  }
  final normalizedExt = extension.startsWith('.') || extension.isEmpty
      ? extension.toLowerCase()
      : '.${extension.toLowerCase()}';
  return '$stem$normalizedExt';
}
