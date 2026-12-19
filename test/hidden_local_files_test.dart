import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/l10n/generated/app_localizations.dart';
import 'package:sone/src/local/audio_metadata.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/playback.dart';
import 'package:sone/src/shell/design.dart';
import 'package:sone/src/shell/hidden_files_sheet.dart';
import 'package:sone/src/shell/model.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test(
    'lists removed files, restores them, and deletes only verified hidden/removed files',
    () async {
      final dir = await Directory.systemTemp.createTemp('sone_hidden_test_');
      final musicDir = Directory('${dir.path}/music')..createSync();
      final outsideDir = Directory('${dir.path}/outside')..createSync();
      addTearDown(() async {
        if (dir.existsSync()) await dir.delete(recursive: true);
      });

      final fileA = File('${musicDir.path}/keep_me.mp3')
        ..writeAsBytesSync(List.filled(2048, 1));
      final fileB = File('${musicDir.path}/trash_me.mp3')
        ..writeAsBytesSync(List.filled(4096, 2));
      final outsideFile = File('${outsideDir.path}/secret.mp3')
        ..writeAsBytesSync(List.filled(1024, 3));

      final lib = await LocalLibraryController.open(
        databasePath: '${dir.path}/local.sqlite',
        defaultFolders: [
          LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
        ],
        readMetadata: (path) async => AudioMetadata(
          title: path.split('/').last,
          artist: 'Tester',
          album: 'Album',
          duration: const Duration(seconds: 60),
        ),
        remoteArtworkNetwork: false,
      );
      addTearDown(lib.close);

      await lib.rescan(restoreRemoved: false);
      expect(lib.tracks, hasLength(2));
      expect(lib.hiddenLocalFilesCount, 0);

      // Hide both tracks from catalog (files remain on disk).
      lib.removeTracks({fileA.path, fileB.path});
      expect(lib.tracks, isEmpty);
      expect(lib.hiddenLocalFilesCount, 2);

      final hidden = lib.listHiddenLocalFiles();
      expect(hidden, hasLength(2));
      expect(hidden.first.path, fileB.path); // largest first
      expect(hidden.first.sizeBytes, 4096);
      expect(hidden.first.existsOnDisk, isTrue);
      expect(hidden.first.kind, HiddenLocalFileKind.removed);

      // Restore keep_me.mp3 back into the library.
      await lib.restoreHiddenLocalFile(fileA.path);
      expect(lib.hiddenLocalFilesCount, 1);
      expect(lib.tracks.map((t) => t.localPath), contains(fileA.path));

      // Attempt to delete both trash_me.mp3 and an unindexed outside file.
      final res = await lib.deleteHiddenLocalFiles({
        fileB.path,
        outsideFile.path,
      });
      expect(res.deleted, 1);
      expect(fileB.existsSync(), isFalse);
      expect(outsideFile.existsSync(), isTrue);
      expect(fileA.existsSync(), isTrue);
      expect(lib.hiddenLocalFilesCount, 0);
    },
  );

  test(
    'deleteHiddenLocalFiles refuses substituted files and tracks missing/legacy fingerprints',
    () async {
      final dir = await Directory.systemTemp.createTemp('sone_hidden_guard_');
      final musicDir = Directory('${dir.path}/music')..createSync();
      addTearDown(() async {
        if (dir.existsSync()) await dir.delete(recursive: true);
      });

      final fileA = File('${musicDir.path}/target.mp3')
        ..writeAsBytesSync(List.filled(2048, 1));
      final movedA = '${dir.path}/moved_target.mp3';

      final dbPath = '${dir.path}/local.sqlite';
      final lib = await LocalLibraryController.open(
        databasePath: dbPath,
        defaultFolders: [
          LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
        ],
        readMetadata: (path) async => AudioMetadata(
          title: path.split('/').last,
          artist: 'Tester',
          album: 'Album',
          duration: const Duration(seconds: 60),
        ),
        remoteArtworkNetwork: false,
      );
      addTearDown(lib.close);

      await lib.rescan(restoreRemoved: false);
      lib.removeTracks({fileA.path});
      expect(lib.hiddenLocalFilesCount, 1);

      // Move A away and place a different file B at the same path (even with
      // the exact same size and mtime, audio content signature must reject it).
      final originalStat = fileA.statSync();
      fileA.renameSync(movedA);
      final sameSizeDifferentContent = List<int>.generate(
        originalStat.size,
        (i) => (i * 19 + 7) % 251,
      );
      final fileB = File(fileA.path)
        ..writeAsBytesSync(sameSizeDifferentContent)
        ..setLastModifiedSync(originalStat.modified);

      final res = await lib.deleteHiddenLocalFiles({fileB.path});
      expect(res.deleted, 0);
      expect(res.failed, 1);
      expect(fileB.existsSync(), isTrue);
      expect(lib.hiddenLocalFilesCount, 1);

      // Also refuse a different-size replacement.
      fileB.writeAsBytesSync(List.filled(4096, 9));
      final res2 = await lib.deleteHiddenLocalFiles({fileB.path});
      expect(res2.deleted, 0);
      expect(res2.failed, 1);
      expect(fileB.existsSync(), isTrue);

      // Also verify legacy rows without fingerprint are refused safely.
      await lib.close();
      final rawDb = sqlite3.open(dbPath);
      rawDb.execute(
        'UPDATE local_removed_track SET size = NULL, mtime_ms = NULL',
      );
      rawDb.dispose();

      final lib2 = await LocalLibraryController.open(
        databasePath: dbPath,
        defaultFolders: [
          LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
        ],
        remoteArtworkNetwork: false,
      );
      addTearDown(lib2.close);
      final legacyRes = await lib2.deleteHiddenLocalFiles({fileB.path});
      expect(legacyRes.deleted, 0);
      expect(legacyRes.failed, 1);
      expect(fileB.existsSync(), isTrue);
    },
  );

  test(
    'auto-hidden exact duplicates appear in hidden files and survive queue cleanup on delete',
    () async {
      final dir = await Directory.systemTemp.createTemp('sone_autohidden_');
      final musicDir = Directory('${dir.path}/music')..createSync();
      addTearDown(() async {
        if (dir.existsSync()) await dir.delete(recursive: true);
      });

      final payload = List<int>.generate(2048, (i) => (i * 7 + 3) % 251);
      File('${musicDir.path}/song.mp3').writeAsBytesSync(payload);
      final copyFile = File('${musicDir.path}/song (1).mp3')
        ..writeAsBytesSync(payload);

      final lib = await LocalLibraryController.open(
        databasePath: '${dir.path}/local.sqlite',
        defaultFolders: [
          LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
        ],
        readMetadata: (path) async => const AudioMetadata(
          title: 'Song',
          artist: 'Artist',
          album: 'Album',
          duration: Duration(seconds: 60),
        ),
        remoteArtworkNetwork: false,
      );
      addTearDown(lib.close);

      await lib.rescan(restoreRemoved: false);
      expect(lib.tracks, hasLength(1));
      expect(lib.hiddenLocalFilesCount, 1);
      final hidden = lib.listHiddenLocalFiles();
      expect(hidden, hasLength(1));
      expect(hidden.single.path, copyFile.path);
      expect(hidden.single.kind, HiddenLocalFileKind.duplicate);

      // Restoring auto-hidden duplicate makes both visible.
      await lib.restoreHiddenLocalFile(copyFile.path);
      expect(lib.tracks, hasLength(2));
      expect(lib.hiddenLocalFilesCount, 0);
    },
  );

  testWidgets(
    'hidden files sheet resets filter when last duplicate is restored and drops deleted tracks from queue',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('sone_hidden_ui_');
      final musicDir = Directory('${dir.path}/music')..createSync();
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });

      final payload = List<int>.generate(2048, (i) => (i * 11 + 5) % 251);
      final trackA = File('${musicDir.path}/a.mp3')..writeAsBytesSync(payload);
      final dupA = File('${musicDir.path}/a (1).mp3')
        ..writeAsBytesSync(payload);
      final trackB = File('${musicDir.path}/b.mp3')
        ..writeAsBytesSync(List<int>.generate(2048, (i) => (i * 13 + 1) % 251));
      final trackC = File('${musicDir.path}/c.mp3')
        ..writeAsBytesSync(List<int>.generate(2048, (i) => (i * 17 + 2) % 251));

      final lib = LocalLibraryController.openSync(
        databasePath: '${dir.path}/local.sqlite',
        defaultFolders: [
          LocalFolder(path: musicDir.path, label: 'Music', addedAtMs: 0),
        ],
        readMetadata: (path) async => AudioMetadata(
          title: path.split('/').last,
          artist: 'Artist',
          album: 'Album',
          duration: const Duration(seconds: 60),
        ),
        remoteArtworkNetwork: false,
      );
      await tester.runAsync(() => lib.rescan(restoreRemoved: false));

      final playback = PlaybackController(_DummyAudioEngine());
      final shell = ShellController(playback: playback, localLibrary: lib);
      try {
        // Queue [A, B, C]; then hide B and delete it physically.
        await tester.runAsync(() async {
          await playback.setQueue([
            PlayableTrack(
              lib.trackForPath(trackA.path)!,
              () async => trackA.path,
            ),
            PlayableTrack(
              lib.trackForPath(trackB.path)!,
              () async => trackB.path,
            ),
            PlayableTrack(
              lib.trackForPath(trackC.path)!,
              () async => trackC.path,
            ),
          ]);
        });
        lib.removeTracks({trackB.path});
        expect(lib.hiddenLocalFilesCount, 2); // dupA + trackB

        await tester.pumpWidget(
          MaterialApp(
            theme: buildSoneTheme(),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () =>
                      unawaited(showHiddenFilesSheet(context, lib)),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        // Filter by Duplicates (1), then restore dupA.
        final l10n = AppLocalizations.of(
          tester.element(find.byKey(ValueKey('hidden-restore-${dupA.path}'))),
        );
        await tester.tap(find.text(l10n.hiddenFilterDuplicates(1)));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.tap(find.byKey(ValueKey('hidden-restore-${dupA.path}')));
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        // Filter resets automatically so trackB remains visible.
        expect(
          find.byKey(ValueKey('hidden-delete-${trackB.path}')),
          findsOneWidget,
        );

        // Physically delete B through the sheet and verify B leaves the queue.
        await tester.tap(find.byKey(ValueKey('hidden-delete-${trackB.path}')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.byKey(const ValueKey('hidden-delete-confirm')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        // deleteHiddenLocalFiles awaits multiple sequential dart:io hops
        // (type, stat, delete), each resuming via FakeAsync microtasks.
        for (
          var i = 0;
          i < 15 &&
              (trackB.existsSync() ||
                  playback.state.upcoming.any(
                    (t) => t.localPath == trackB.path,
                  ));
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(trackB.existsSync(), isFalse);
        expect(playback.state.upcoming.map((t) => t.localPath), [trackC.path]);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        shell.dispose();
        unawaited(playback.dispose());
        await tester.runAsync(lib.close);
      }
    },
  );
}

final class _DummyAudioEngine implements AudioEngine {
  final _events = StreamController<AudioEvent>.broadcast();

  @override
  Stream<AudioEvent> get events => _events.stream;

  @override
  void cancelPending() {}

  @override
  Future<void> dispose() => _events.close();

  @override
  Future<AudioProgress?> open(String localPath, int session) async =>
      const AudioProgress(0, Duration.zero, Duration(seconds: 60), true);

  @override
  Future<void> pause() async {}

  @override
  Future<void> play() async {}

  @override
  Future<Duration?> seek(Duration position) async => position;

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> stop() async {}
}
