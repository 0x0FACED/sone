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
