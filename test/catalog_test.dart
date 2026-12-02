import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/catalog.dart';
import 'package:sone/src/library.dart';
import 'package:sqlite3/sqlite3.dart';

Track track(int chat, int message, String title) => Track(
  chatId: chat,
  messageId: message,
  title: title,
  artist: 'Artist',
  duration: const Duration(seconds: 12),
);

void main() {
  test('restart restores selection and merges only matching identities', () {
    final dir = Directory.systemTemp.createTempSync('sone_catalog_test_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/catalog.sqlite';
    final first = Catalog.open(path);
    try {
      first.selectChat(5, const SourceChat(-10, 'One source'));
      first.selectChat(9, const SourceChat(-20, 'Other account'));
      first.savePage(5, [
        track(-10, 100, 'old title'),
        track(-10, 150, 'latest'),
      ]);
      first.savePage(5, [
        track(-10, 100, 'edited title'),
        track(-20, 100, 'other chat'),
      ]);
      first.savePage(9, [track(-10, 100, 'private')]);
    } finally {
      first.close();
    }

    final reopened = Catalog.open(path);
    addTearDown(reopened.close);
    expect(reopened.selectedChat(5)?.title, 'One source');
    expect(reopened.selectedChat(9)?.id, -20);
    expect(reopened.selectedChat(7), isNull);
    final tracks = reopened.tracks(5, -10, limit: 10);
    expect(tracks.map((track) => track.title), ['latest', 'edited title']);
    expect(tracks.last.duration, const Duration(seconds: 12));
    expect(reopened.tracks(5, -10, limit: 1).single.messageId, 150);
    expect(reopened.tracks(5, -20, limit: 10).single.title, 'other chat');
    expect(reopened.tracks(9, -10, limit: 10).single.title, 'private');
  });
  test(
    'retains cached attribution when Telegram lacks tags and persists album',
    () {
      final dir = Directory.systemTemp.createTempSync('sone_catalog_tags_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/catalog.sqlite';
      final catalog = Catalog.open(path);
      catalog.savePage(1, const [
        Track(
          chatId: -10,
          messageId: 1,
          title: 'Title',
          artist: 'Tagged artist',
          album: 'Tagged album',
          duration: Duration(seconds: 9),
        ),
      ]);
      catalog.savePage(1, const [
        Track(
          chatId: -10,
          messageId: 1,
          title: 'Edited title',
          artist: '',
          duration: Duration.zero,
        ),
      ]);
      catalog.close();
      final reopened = Catalog.open(path);
      addTearDown(reopened.close);
      final saved = reopened.tracks(1, -10).single;
      expect(saved.artist, 'Tagged artist');
      expect(saved.album, 'Tagged album');
      expect(saved.title, 'Edited title');
      expect(saved.duration, const Duration(seconds: 9));
    },
  );
  test(
    'migrates the existing six-column Telegram catalog without losing rows',
    () {
      final dir = Directory.systemTemp.createTempSync('sone_catalog_legacy_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/catalog.sqlite';
      final db = sqlite3.open(path);
      db.execute('''
      CREATE TABLE track (
        account_id INTEGER NOT NULL, chat_id INTEGER NOT NULL,
        message_id INTEGER NOT NULL, title TEXT NOT NULL, artist TEXT NOT NULL,
        duration_us INTEGER NOT NULL,
        PRIMARY KEY (account_id, chat_id, message_id)
      ) WITHOUT ROWID;
      INSERT INTO track VALUES (1, -10, 7, 'Old title', 'Old artist', 9000000);
    ''');
      db.dispose();
      final catalog = Catalog.open(path);
      addTearDown(catalog.close);
      final saved = catalog.tracks(1, -10).single;
      expect(saved.title, 'Old title');
      expect(saved.artist, 'Old artist');
      expect(saved.album, '');
      expect(saved.duration, const Duration(seconds: 9));
    },
  );
}
