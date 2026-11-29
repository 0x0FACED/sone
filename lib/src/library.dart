final class Track {
  const Track({
    required this.chatId,
    required this.messageId,
    required this.title,
    required this.artist,
    required this.duration,
    this.album = '',
    this.localPath,
    this.sourceKey,
  });

  final int chatId;
  final int messageId;
  final String title;
  final String artist;
  final Duration duration;
  final String album;
  final String? localPath;
  final String? sourceKey;

  bool get isLocal => localPath != null;

  /// Stable identity across both local files and Telegram messages.
  Object get identity => localPath ?? (chatId, messageId);
}

final class SourceChat {
  const SourceChat(this.id, this.title, {this.isSavedMessages = false});

  final int id;
  final String title;
  final bool isSavedMessages;
}
