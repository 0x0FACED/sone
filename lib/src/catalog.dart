import 'package:sqlite3/sqlite3.dart';

import 'library.dart';

/// Only Telegram message identities are durable; file IDs and paths are not.
final class Catalog {
  Catalog.open(String path) : _db = sqlite3.open(path) {
    try {
      _db.execute('''
        CREATE TABLE IF NOT EXISTS selected_chat (
          account_id INTEGER PRIMARY KEY,
          chat_id INTEGER NOT NULL,
          title TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS track (
          account_id INTEGER NOT NULL,
          chat_id INTEGER NOT NULL,
          message_id INTEGER NOT NULL,
          title TEXT NOT NULL,
          artist TEXT NOT NULL,
          duration_us INTEGER NOT NULL,
          album TEXT NOT NULL DEFAULT '',
          PRIMARY KEY (account_id, chat_id, message_id)
        ) WITHOUT ROWID;
      ''');
      if (!_db
          .select('PRAGMA table_info(track)')
          .any((row) => row['name'] == 'album')) {
        _db.execute(
          "ALTER TABLE track ADD COLUMN album TEXT NOT NULL DEFAULT ''",
        );
      }
    } catch (_) {
      _db.dispose();
      rethrow;
    }
  }

  final Database _db;

  SourceChat? selectedChat(int accountId) {
    final rows = _db.select(
      'SELECT chat_id, title FROM selected_chat WHERE account_id = ?',
      [accountId],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    final id = row['chat_id'] as int;
    return SourceChat(
      id,
      row['title'] as String,
      isSavedMessages: id == accountId,
    );
  }

  void selectChat(int accountId, SourceChat chat) => _db.execute(
    '''
    INSERT INTO selected_chat (account_id, chat_id, title) VALUES (?, ?, ?)
    ON CONFLICT (account_id) DO UPDATE SET
      chat_id = excluded.chat_id, title = excluded.title
  ''',
    [accountId, chat.id, chat.title],
  );

  void savePage(int accountId, List<Track> tracks) {
    if (tracks.isEmpty) return;
    final insert = _db.prepare('''
      INSERT INTO track (account_id, chat_id, message_id, title, artist, duration_us, album)
      VALUES (?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT (account_id, chat_id, message_id) DO UPDATE SET
        title = excluded.title,
        artist = CASE WHEN excluded.artist <> '' THEN excluded.artist ELSE track.artist END,
        album = CASE WHEN excluded.album <> '' THEN excluded.album ELSE track.album END,
        duration_us = CASE WHEN excluded.duration_us > 0 THEN excluded.duration_us ELSE track.duration_us END
    ''');
    try {
      _db.execute('BEGIN');
      try {
        for (final track in tracks) {
          insert.execute([
            accountId,
            track.chatId,
            track.messageId,
            track.title,
            track.artist,
            track.duration.inMicroseconds,
            track.album,
          ]);
        }
        _db.execute('COMMIT');
      } catch (_) {
        _db.execute('ROLLBACK');
        rethrow;
      }
    } finally {
      insert.dispose();
    }
  }

  List<Track> tracks(int accountId, int chatId, {int? limit}) => _db
      .select(
        '''
        SELECT message_id, title, artist, duration_us, album FROM track
        WHERE account_id = ? AND chat_id = ? ORDER BY message_id DESC LIMIT ?
      ''',
        [accountId, chatId, limit ?? -1],
      )
      .map(
        (row) => Track(
          chatId: chatId,
          messageId: row['message_id'] as int,
          title: row['title'] as String,
          artist: row['artist'] as String,
          album: row['album'] as String,
          duration: Duration(microseconds: row['duration_us'] as int),
        ),
      )
      .toList();

  void close() => _db.dispose();
}
