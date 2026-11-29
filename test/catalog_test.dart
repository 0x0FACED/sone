import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/catalog.dart';
import 'package:sone/src/library.dart';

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
}
