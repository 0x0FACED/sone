import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/l10n/generated/app_localizations.dart';
import 'package:sone/src/discovery/external_search_controller.dart';
import 'package:sone/src/discovery/youtube_explode_discovery.dart';
import 'package:sone/src/discovery/yt_dlp_discovery.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/local/audio_metadata.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/network_proxy.dart';
import 'package:sone/src/shell/components.dart';
import 'package:sone/src/shell/search_view.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart' as yt;

void main() {
  group('YtDlpDiscoveryClient parsing', () {
    test(
      'parseSearchOutput handles YouTube, SoundCloud, Topic channels, and dedupe',
      () {
        const ndjson = '''
{"_type":"playlist","id":"PL123","title":"Ignored Playlist"}
{"id":"abc123","title":"Logic - Confessions of a Dangerous Mind","uploader":"Logic - Topic","duration":285,"webpage_url":"https://www.youtube.com/watch?v=abc123","extractor_key":"Youtube","thumbnails":[{"url":"https://img.example/small.jpg"},{"url":"https://img.example/large.jpg"}]}
{"id":"abc123","title":"Duplicate entry","url":"https://www.youtube.com/watch?v=abc123"}
{"id":"sc999","track":"Night Drive","artist":"Harbor","duration":192.4,"webpage_url":"https://soundcloud.com/harbor/night-drive","extractor_key":"Soundcloud","thumbnail":"https://img.example/sc.jpg"}
{"id":"flat1","title":"Only Title","channel":"Some Artist","duration":120}
''';

        final items = YtDlpDiscoveryClient.parseSearchOutput(
          ndjson,
          ExternalSearchSource.youtube,
        );
        expect(items.length, 3);

        expect(items[0].title, 'Confessions of a Dangerous Mind');
        expect(items[0].artist, 'Logic');
        expect(items[0].duration, const Duration(seconds: 285));
        expect(items[0].source, ExternalSearchSource.youtube);
        expect(items[0].thumbnailUrl, 'https://img.example/large.jpg');

        expect(items[1].title, 'Night Drive');
        expect(items[1].artist, 'Harbor');
        expect(items[1].duration, const Duration(seconds: 192));
        expect(items[1].source, ExternalSearchSource.soundcloud);
        expect(items[1].thumbnailUrl, 'https://img.example/sc.jpg');

        expect(items[2].title, 'Only Title');
        expect(items[2].artist, 'Some Artist');
        expect(items[2].webpageUrl, 'https://www.youtube.com/watch?v=flat1');
      },
    );

    test('parseProgressLine and isDirectUrl handle expected formats', () {
      final dl = YtDlpDiscoveryClient.parseProgressLine(
        '[download]  47.5% of ~  4.12MiB at    1.20MiB/s ETA 00:02',
      );
      expect(dl?.phase, ExternalDownloadPhase.downloading);
      expect(dl?.fraction, closeTo(0.475, 0.001));

      final conv = YtDlpDiscoveryClient.parseProgressLine(
        '[ExtractAudio] Destination: /tmp/song.opus',
      );
      expect(conv?.phase, ExternalDownloadPhase.converting);

      expect(
        YtDlpDiscoveryClient.isDirectUrl('https://youtu.be/abc123'),
        isTrue,
      );
      expect(YtDlpDiscoveryClient.isDirectUrl('logic confessions'), isFalse);
    });
  });

  group('YoutubeExplodeDiscoveryClient', () {
    test('maps videos and supports YouTube on the current platform', () async {
      final client = YoutubeExplodeDiscoveryClient();
      addTearDown(client.dispose);
      expect(client.isSupported, isTrue);
      expect(
        await client.checkAvailable(source: ExternalSearchSource.youtube),
        isTrue,
      );
      expect(
        await client.checkAvailable(source: ExternalSearchSource.soundcloud),
        isFalse,
      );
      expect(client.supportedSources, {ExternalSearchSource.youtube});

      final video = yt.Video(
        yt.VideoId('dQw4w9WgXcQ'),
        'NEFFEX - Rumors',
        'NEFFEX - Topic',
        yt.ChannelId('UC1234567890123456789012'),
        null,
        null,
        null,
        '',
        const Duration(seconds: 212),
        const yt.ThumbnailSet('dQw4w9WgXcQ'),
        const [],
        const yt.Engagement(0, null, null),
        false,
      );
      final item = YoutubeExplodeDiscoveryClient.mapVideo(video);
      expect(item.id, 'youtube:dQw4w9WgXcQ');
      expect(item.title, 'Rumors');
      expect(item.artist, 'NEFFEX');
      expect(item.duration, const Duration(seconds: 212));
      expect(item.webpageUrl, 'https://www.youtube.com/watch?v=dQw4w9WgXcQ');
      expect(item.source, ExternalSearchSource.youtube);
      expect(
        item.thumbnailUrl,
        'https://img.youtube.com/vi/dQw4w9WgXcQ/hqdefault.jpg',
      );

      await expectLater(
        client.search('query', source: ExternalSearchSource.soundcloud),
        throwsA(
          isA<ExternalDiscoveryException>().having(
            (error) => error.message,
            'message',
            contains('SoundCloud'),
          ),
        ),
      );
    });
  });

  group('ExternalSearchController', () {
    test(
      'denied yt-dlp launch reports the OS error without exposing arguments',
      () async {
        final root = await Directory.systemTemp.createTemp('sone_exec_');
        addTearDown(() => root.delete(recursive: true));
        await File('${root.path}/yt-dlp').create();
        final proxy = ValueNotifier<NetworkProxyPrefs>(
          const NetworkProxyPrefs(
            enabled: true,
            host: '127.0.0.1',
            username: 'test',
            password: 'private-proxy-password',
          ),
        );
        addTearDown(proxy.dispose);
        final controller = ExternalSearchController(
          client: YtDlpDiscoveryClient(environment: {'PATH': root.path}),
          proxyPrefs: proxy,
          onPlayTrack: (_) {},
        );
        addTearDown(controller.dispose);

        await controller.search('private-query');

        expect(controller.isSearching, isFalse);
        expect(controller.searchError, contains('yt-dlp'));
        expect(controller.searchError, contains('13')); // EACCES
        expect(
          controller.searchError,
          isNot(contains('private-proxy-password')),
        );
        expect(controller.searchError, isNot(contains('private-query')));
      },
      skip: !Platform.isLinux,
    );

    test(
      'plays from temp preview without indexing and imports permanent download to library',
      () async {
        final root = Directory.systemTemp.createTempSync(
          'sone_discovery_test_',
        );
        addTearDown(() => root.deleteSync(recursive: true));

        final dbPath = '${root.path}/local.sqlite';
        final previewDir = Directory('${root.path}/preview');
        final downloadsDir = Directory('${root.path}/downloads');

        final local = LocalLibraryController.openSync(
          databasePath: dbPath,
          defaultFolders: const [],
        );
        addTearDown(local.close);

        final client = _FakeDiscoveryClient();
        final played = <Track>[];
        final controller = ExternalSearchController(
          client: client,
          localLibrary: local,
          onPlayTrack: played.add,
          currentPlayingPath: () =>
              played.isEmpty ? null : played.last.localPath,
          previewDirectory: previewDir,
          downloadsDirectory: downloadsDir,
        );
        addTearDown(controller.dispose);

        await Future<void>.delayed(Duration.zero);
        expect(controller.toolStatus, ExternalToolStatus.available);

        await controller.search('harbor');
        expect(controller.results.length, 2);

        // 1. Play preview -> writes to previewDir and does NOT add to LocalLibraryController.
        final first = controller.results.first;
        await controller.playResult(first);
        expect(played.length, 1);
        expect(played.single.localPath!.startsWith(previewDir.path), isTrue);
        expect(local.tracks, isEmpty);

        // 2. Download permanently -> writes to downloadsDir and indexes immediately.
        await controller.downloadResult(first);
        expect(
          controller.stateFor(first.id).status,
          ExternalItemTaskStatus.downloaded,
        );
        expect(local.tracks.length, 1);
        expect(local.tracks.single.title, first.title);
        expect(local.tracks.single.artist, first.artist);
        expect(
          local.tracks.single.localPath!.startsWith(downloadsDir.path),
          isTrue,
        );

        // 3. Subsequent Play reuses the permanent library file without re-downloading.
        final prevDownloadCount = client.downloadCalls;
        await controller.playResult(first);
        expect(client.downloadCalls, prevDownloadCount);
        expect(played.last.localPath, local.tracks.single.localPath);
      },
    );

    test('superseding search cancels older search cleanly', () async {
      final gate = Completer<void>();
      final client = _FakeDiscoveryClient()..beforeSearch = (_) => gate.future;
      final controller = ExternalSearchController(
        client: client,
        onPlayTrack: (_) {},
      );
      addTearDown(controller.dispose);
      await Future<void>.delayed(Duration.zero);

      final firstSearch = controller.search('first');
      final secondSearch = controller.search('second');
      gate.complete();
      await Future.wait([firstSearch, secondSearch]);

      expect(controller.query, 'second');
      expect(controller.results.first.title, contains('second'));
    });

    test(
      'ignores a late availability result for the previous source',
      () async {
        const youtube = ExternalSearchSource.youtube;
        const soundcloud = ExternalSearchSource.soundcloud;
        final soundcloudCheck = Completer<bool>();
        final client = _FakeDiscoveryClient()
          ..availabilityGates[soundcloud] = soundcloudCheck;
        final controller = ExternalSearchController(
          client: client,
          onPlayTrack: (_) {},
        );
        addTearDown(controller.dispose);
        await controller.search('harbor');

        controller.setSource(soundcloud);
        expect(controller.results, isEmpty);
        expect(controller.toolStatus, ExternalToolStatus.checking);
        controller.setSource(youtube);
        await Future<void>.delayed(Duration.zero);
        soundcloudCheck.complete(false);
        await Future<void>.delayed(Duration.zero);

        expect(controller.toolStatus, ExternalToolStatus.available);
        expect(controller.results.first.source, youtube);
        expect(client.checkedSources, [youtube, soundcloud]);
        controller.setSource(soundcloud);
        expect(controller.toolStatus, ExternalToolStatus.missing);
        expect(controller.isSearching, isFalse);
        expect(controller.results, isEmpty);
      },
    );

    test('discards a late missing-binary error from an old search', () async {
      const youtube = ExternalSearchSource.youtube;
      const soundcloud = ExternalSearchSource.soundcloud;
      final searchStarted = Completer<void>();
      final oldSearch = Completer<void>();
      final client = _FakeDiscoveryClient()
        ..beforeSearch = (source) async {
          if (source != soundcloud) return;
          searchStarted.complete();
          await oldSearch.future;
        };
      final controller = ExternalSearchController(
        client: client,
        onPlayTrack: (_) {},
      );
      addTearDown(controller.dispose);
      final searching = controller.search('https://soundcloud.com/a/b');
      await searchStarted.future;

      await controller.search('https://youtu.be/dQw4w9WgXcQ');
      oldSearch.completeError(
        const ExternalDiscoveryException(
          'yt-dlp missing',
          isMissingBinary: true,
        ),
      );
      await searching;

      expect(controller.source, youtube);
      expect(controller.results.first.source, youtube);
      expect(controller.toolStatus, ExternalToolStatus.available);
      expect(controller.searchError, isNull);
      controller.setSource(soundcloud);
      expect(controller.toolStatus, ExternalToolStatus.available);
      expect(controller.query, 'https://youtu.be/dQw4w9WgXcQ');
      expect(controller.hasSearched, isFalse);
      expect(controller.results, isEmpty);
      expect(client.lastSource, youtube);
    });

    test(
      'switches tabs for submitted links, not for explicit tab changes',
      () async {
        const youtube = ExternalSearchSource.youtube;
        const soundcloud = ExternalSearchSource.soundcloud;
        const link = 'https://soundcloud.com/artist/track';
        final client = _FakeDiscoveryClient();
        final controller = ExternalSearchController(
          client: client,
          onPlayTrack: (_) {},
        );
        addTearDown(controller.dispose);

        await controller.search(link);
        expect(controller.source, soundcloud);
        expect(client.lastSource, soundcloud);
        controller.setSource(youtube);
        expect(controller.source, youtube);
        expect(controller.query, link);
        expect(controller.results, isEmpty);
        expect(controller.isSearching, isFalse);
        expect(client.lastSource, soundcloud);
      },
    );

    for (final permanent in [false, true]) {
      final action = permanent ? 'download' : 'preview';
      test('late $action failure marks only its own source missing', () async {
        const youtube = ExternalSearchSource.youtube;
        const soundcloud = ExternalSearchSource.soundcloud;
        final client = _FakeDiscoveryClient()..pendingDownloads = [];
        final controller = ExternalSearchController(
          client: client,
          onPlayTrack: (_) {},
        );
        addTearDown(controller.dispose);
        await controller.search('https://soundcloud.com/artist/track');
        final item = controller.results.first;
        final pending = permanent
            ? controller.downloadResult(item)
            : controller.playResult(item);
        await Future<void>.delayed(Duration.zero);

        await controller.search('https://youtu.be/dQw4w9WgXcQ');
        client.pendingDownloads!.single.result.completeError(
          const ExternalDiscoveryException(
            'yt-dlp missing',
            isMissingBinary: true,
          ),
        );
        await pending;

        expect(controller.source, youtube);
        expect(controller.toolStatus, ExternalToolStatus.available);
        expect(controller.results.first.source, youtube);
        expect(controller.searchError, isNull);
        controller.setSource(soundcloud);
        expect(controller.toolStatus, ExternalToolStatus.missing);
        expect(controller.results, isEmpty);
      });

      test('cancelled $action cannot overwrite its retry', () async {
        final root = Directory.systemTemp.createTempSync(
          'sone_discovery_race_',
        );
        addTearDown(() => root.deleteSync(recursive: true));
        final client = _FakeDiscoveryClient()..pendingDownloads = [];
        final played = <Track>[];
        final controller = ExternalSearchController(
          client: client,
          onPlayTrack: played.add,
          previewDirectory: Directory('${root.path}/preview'),
          downloadsDirectory: Directory('${root.path}/downloads'),
        );
        addTearDown(controller.dispose);
        await controller.search('harbor');
        final item = controller.results.first;
        final run = permanent
            ? controller.downloadResult
            : controller.playResult;
        final initial = run(item);
        await Future<void>.delayed(Duration.zero);
        controller.cancelItem(item.id);
        final retry = run(item);
        await Future<void>.delayed(Duration.zero);

        final [oldAttempt, newAttempt] = client.pendingDownloads!;
        expect(oldAttempt.isCancelled!(), isTrue);
        expect(newAttempt.isCancelled!(), isFalse);
        newAttempt.onProgress!(
          const ExternalDownloadProgress(
            phase: ExternalDownloadPhase.downloading,
            fraction: 0.6,
          ),
        );
        oldAttempt.onProgress!(
          const ExternalDownloadProgress(
            phase: ExternalDownloadPhase.downloading,
            fraction: 0.2,
          ),
        );
        expect(controller.stateFor(item.id).progress, 0.6);

        final retryPath = '${root.path}/retry.m4a';
        newAttempt.result.complete(retryPath);
        await retry;
        oldAttempt.result.complete('${root.path}/old.m4a');
        await initial;

        if (permanent) {
          expect(controller.stateFor(item.id).downloadedPath, retryPath);
        } else {
          expect(played.single.localPath, retryPath);
          expect(
            controller.stateFor(item.id).status,
            ExternalItemTaskStatus.idle,
          );
        }
      });
    }
  });

  group('SearchView widget', () {
    testWidgets('hides source selector when the client only supports YouTube', (
      tester,
    ) async {
      final client = _FakeDiscoveryClient()
        ..sources = const {ExternalSearchSource.youtube};
      final controller = ExternalSearchController(
        client: client,
        onPlayTrack: (_) {},
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
          home: Scaffold(
            body: SearchView(compact: true, controller: controller),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      final l10n = AppLocalizations.of(tester.element(find.byType(SearchView)));
      expect(controller.source, ExternalSearchSource.youtube);
      expect(
        find.byKey(const ValueKey('search-source-soundcloud')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('search-source-youtube')), findsNothing);
      expect(
        find.byKey(const ValueKey('external-search-field')),
        findsOneWidget,
      );
      expect(
        find.text(l10n.searchExternalHint(l10n.searchSourceYoutube)),
        findsOneWidget,
      );
      expect(
        find.text(l10n.searchEmptyPromptHint(l10n.searchSourceYoutube)),
        findsOneWidget,
      );
      expect(find.text(l10n.searchMissingToolTitle), findsNothing);
    });

    testWidgets(
      'only SoundCloud requires yt-dlp and retries the current draft',
      (tester) async {
        tester.view.physicalSize = const Size(320, 480);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final client = _FakeDiscoveryClient()
          ..unavailableSources.add(ExternalSearchSource.soundcloud);
        final controller = ExternalSearchController(
          client: client,
          onPlayTrack: (_) {},
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('ru'),
            home: Scaffold(
              body: SearchView(compact: true, controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final l10n = AppLocalizations.of(
          tester.element(find.byType(SearchView)),
        );
        final field = find.byKey(const ValueKey('external-search-field'));
        final youtube = find.byKey(const ValueKey('search-source-youtube'));
        final soundcloud = find.byKey(
          const ValueKey('search-source-soundcloud'),
        );
        final missingTool = find.text(l10n.searchMissingToolTitle);
        final checkAgain = find.text(l10n.searchCheckAgain);
        expect(missingTool, findsNothing);

        await tester.enterText(field, 'harbor');
        await tester.tap(soundcloud);
        await tester.pumpAndSettle();
        expect(missingTool, findsOneWidget);
        expect(find.text(l10n.searchMissingToolHint), findsOneWidget);
        expect(checkAgain, findsOneWidget);
        expect(controller.query, 'harbor');
        expect(client.lastSource, isNull);

        await tester.tap(youtube);
        await tester.pumpAndSettle();
        expect(missingTool, findsNothing);
        expect(checkAgain, findsNothing);
        expect(find.text('harbor Track 1'), findsOneWidget);
        expect(client.lastSource, ExternalSearchSource.youtube);

        await tester.tap(soundcloud);
        await tester.pumpAndSettle();
        expect(missingTool, findsOneWidget);
        expect(find.text('harbor Track 1'), findsNothing);
        await tester.enterText(field, 'coast');
        client.unavailableSources.clear();
        await tester.tap(checkAgain);
        await tester.pumpAndSettle();

        expect(missingTool, findsNothing);
        expect(client.lastSource, ExternalSearchSource.soundcloud);
        expect(controller.query, 'coast');
        expect(find.text('coast Track 1'), findsOneWidget);
      },
    );

    testWidgets(
      'searches, switches source, previews, and downloads to library',
      (tester) async {
        final root = Directory.systemTemp.createTempSync('sone_search_ui_');
        addTearDown(() => root.deleteSync(recursive: true));

        final client = _FakeDiscoveryClient();
        final played = <Track>[];
        final controller = ExternalSearchController(
          client: client,
          onPlayTrack: played.add,
          previewDirectory: Directory('${root.path}/preview'),
          downloadsDirectory: Directory('${root.path}/downloads'),
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('en'),
            home: Scaffold(
              body: SearchView(compact: false, controller: controller),
            ),
          ),
        );
        await tester.pump();

        await tester.enterText(
          find.byKey(const ValueKey('external-search-field')),
          'neon coast',
        );
        await tester.tap(find.byKey(const ValueKey('external-search-submit')));
        await tester.pump();
        await tester.pump();

        expect(find.text('neon coast Track 1'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('search-source-soundcloud')),
        );
        await tester.pump();
        await tester.pump();
        expect(client.lastSource, ExternalSearchSource.soundcloud);

        final firstId = controller.results.first.id;
        await tester.tap(find.text('neon coast Track 2'));
        await tester.pump();
        await tester.pump();
        expect(played, hasLength(1));
        expect(played.single.title, 'neon coast Track 2');
        expect(
          controller.stateFor(controller.results[1].id).status,
          ExternalItemTaskStatus.idle,
        );

        await tester.tap(
          find.descendant(
            of: find.byKey(ValueKey('external-download-$firstId')),
            matching: find.byType(IconButton),
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(
          controller.stateFor(firstId).status,
          ExternalItemTaskStatus.downloaded,
        );
        expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);
        expect(client.downloadCalls, 2);
      },
    );

    test(
      'buildSearchArgs and buildDownloadArgs include proxy only when set',
      () {
        final proxyUri = Uri.parse('socks5h://u%3A1:p%402@127.0.0.1:1080');
        final searchWithProxy = YtDlpDiscoveryClient.buildSearchArgs(
          'eminem',
          source: ExternalSearchSource.youtube,
          proxyUri: proxyUri,
        );
        expect(
          searchWithProxy,
          containsAllInOrder(['--proxy', proxyUri.toString()]),
        );

        final searchNoProxy = YtDlpDiscoveryClient.buildSearchArgs(
          'eminem',
          source: ExternalSearchSource.youtube,
        );
        expect(searchNoProxy, isNot(contains('--proxy')));

        const item = ExternalTrackResult(
          id: 'yt:1',
          title: 'Title',
          artist: 'Artist',
          duration: Duration(seconds: 60),
          webpageUrl: 'https://www.youtube.com/watch?v=1',
          source: ExternalSearchSource.youtube,
        );
        final dlWithProxy = YtDlpDiscoveryClient.buildDownloadArgs(
          item,
          outputTemplate: '/tmp/out.%(ext)s',
          savePermanent: false,
          proxyUri: proxyUri,
        );
        expect(
          dlWithProxy,
          containsAllInOrder(['--proxy', proxyUri.toString()]),
        );
      },
    );

    test(
      'ExternalSearchController forwards active proxy and sweeps stale preview files',
      () async {
        final root = Directory.systemTemp.createTempSync('sone_proxy_ctrl_');
        addTearDown(() => root.deleteSync(recursive: true));

        final previewDir = Directory('${root.path}/preview')..createSync();
        final stale = File('${previewDir.path}/leftover.m4a')
          ..writeAsBytesSync(const [1, 2, 3]);
        final downloadsDir = Directory('${root.path}/downloads')..createSync();
        final stalePartial = File('${downloadsDir.path}/song.m4a.sone-part')
          ..writeAsBytesSync(const [4, 5, 6]);
        final userPartial = File('${downloadsDir.path}/manual.part')
          ..writeAsBytesSync(const [7, 8, 9]);

        final proxy = ValueNotifier<NetworkProxyPrefs>(
          const NetworkProxyPrefs(
            enabled: true,
            type: NetworkProxyType.socks5,
            host: '127.0.0.1',
            port: 1080,
            username: 'alice',
            password: 'secret',
          ),
        );
        addTearDown(proxy.dispose);

        final client = _FakeDiscoveryClient();
        final controller = ExternalSearchController(
          client: client,
          onPlayTrack: (_) {},
          proxyPrefs: proxy,
          previewDirectory: previewDir,
          downloadsDirectory: downloadsDir,
        );
        addTearDown(controller.dispose);

        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(stale.existsSync(), isFalse);
        expect(stalePartial.existsSync(), isFalse);
        expect(userPartial.existsSync(), isTrue);

        await controller.search('test');
        expect(
          client.lastProxyUri?.toString(),
          'socks5h://alice:secret@127.0.0.1:1080',
        );

        await controller.playResult(controller.results.first);
        expect(
          client.lastDownloadProxyUri?.toString(),
          'socks5h://alice:secret@127.0.0.1:1080',
        );

        proxy.value = proxy.value.copyWith(enabled: false);
        await controller.search('test2');
        expect(client.lastProxyUri, isNull);
      },
    );

    test(
      'importExternalTrack keeps parsed artist/title over uploader tags and builds ffmpeg tag rewrite args',
      () async {
        final root = Directory.systemTemp.createTempSync('sone_tag_override_');
        addTearDown(() => root.deleteSync(recursive: true));

        final file = File('${root.path}/NEFFEX - Rumors.m4a')
          ..writeAsBytesSync(List<int>.filled(320, 7));

        final local = LocalLibraryController.openSync(
          databasePath: '${root.path}/local.sqlite',
          readMetadata: (_) async => const AudioMetadata(
            title: 'NEFFEX - Rumors',
            artist: 'Taj Tracks',
            album: '',
            duration: Duration(minutes: 3),
            artists: ['Taj Tracks', 'Other'],
          ),
        );
        addTearDown(local.close);

        final track = await local.importExternalTrack(
          file.path,
          folderPath: root.path,
          fallbackTitle: 'Rumors',
          fallbackArtist: 'NEFFEX',
        );
        expect(track, isNotNull);
        expect(track!.title, 'Rumors');
        expect(track.artist, 'NEFFEX');
        expect(track.artists, isEmpty);

        final tagArgs = YtDlpDiscoveryClient.buildTagRewriteArgs(
          '/tmp/in.opus',
          '/tmp/out.opus',
          title: 'Rumors',
          artist: 'NEFFEX',
        );
        expect(
          tagArgs,
          containsAllInOrder([
            '-metadata',
            'title=Rumors',
            '-metadata:s:a',
            'title=Rumors',
            '-metadata',
            'artist=NEFFEX',
            '-metadata:s:a',
            'artist=NEFFEX',
          ]),
        );
      },
    );

    testWidgets(
      'SoneSearchField keeps identical dimensions before, during, and after typing',
      (tester) async {
        final controller = TextEditingController();
        final focusNode = FocusNode();
        addTearDown(controller.dispose);
        addTearDown(focusNode.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SoneSearchField(
                      controller: controller,
                      focusNode: focusNode,
                      hint: 'Search library',
                      label: 'Search',
                      clearLabel: 'Clear',
                      onChanged: (_) {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        final fieldFinder = find.byType(SoneSearchField);
        final rectBefore = tester.getRect(fieldFinder);

        await tester.enterText(fieldFinder, 'NEFFEX');
        await tester.pump();
        final rectTyping = tester.getRect(fieldFinder);
        expect(rectTyping, rectBefore);

        await tester.tap(find.byIcon(Icons.close_rounded));
        await tester.pump();
        expect(tester.getRect(fieldFinder), rectBefore);
      },
    );
  });
}

final class _FakeDiscoveryClient implements ExternalDiscoveryClient {
  @override
  bool isSupported = true;
  final unavailableSources = <ExternalSearchSource>{};
  final checkedSources = <ExternalSearchSource>[];
  final availabilityGates = <ExternalSearchSource, Completer<bool>>{};
  Set<ExternalSearchSource> sources = const {
    ExternalSearchSource.youtube,
    ExternalSearchSource.soundcloud,
  };
  @override
  Set<ExternalSearchSource> get supportedSources => sources;
  int downloadCalls = 0;
  ExternalSearchSource? lastSource;
  Uri? lastProxyUri;
  Uri? lastDownloadProxyUri;
  Future<void> Function(ExternalSearchSource)? beforeSearch;
  List<_PendingDownload>? pendingDownloads;

  @override
  Future<bool> checkAvailable({
    required ExternalSearchSource source,
    String? customBinaryPath,
  }) async {
    checkedSources.add(source);
    final gate = availabilityGates[source];
    if (gate != null) return gate.future;
    return !unavailableSources.contains(source);
  }

  @override
  Future<List<ExternalTrackResult>> search(
    String query, {
    required ExternalSearchSource source,
    int limit = 15,
    String? customBinaryPath,
    Uri? proxyUri,
    bool Function()? isCancelled,
  }) async {
    lastSource = source;
    lastProxyUri = proxyUri;
    final onSearch = beforeSearch;
    if (onSearch != null) await onSearch(source);
    if (isCancelled?.call() ?? false) return const [];
    return [
      ExternalTrackResult(
        id: '${source.name}:1',
        title: '$query Track 1',
        artist: 'Artist One',
        duration: const Duration(seconds: 210),
        webpageUrl: 'https://example.com/${source.name}/1',
        source: source,
      ),
      ExternalTrackResult(
        id: '${source.name}:2',
        title: '$query Track 2',
        artist: 'Artist Two',
        duration: const Duration(seconds: 185),
        webpageUrl: 'https://example.com/${source.name}/2',
        source: source,
      ),
    ];
  }

  @override
  Future<String> downloadToDirectory(
    ExternalTrackResult item, {
    required Directory targetDirectory,
    required bool savePermanent,
    String? customBinaryPath,
    Uri? proxyUri,
    void Function(ExternalDownloadProgress progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    downloadCalls++;
    lastDownloadProxyUri = proxyUri;
    final pending = pendingDownloads;
    if (pending != null) {
      final attempt = _PendingDownload(isCancelled, onProgress);
      pending.add(attempt);
      return attempt.result.future;
    }
    targetDirectory.createSync(recursive: true);
    onProgress?.call(
      const ExternalDownloadProgress(
        phase: ExternalDownloadPhase.downloading,
        fraction: 0.5,
      ),
    );
    await Future<void>.value();
    final safe = item.id.replaceAll(':', '_');
    final file = File('${targetDirectory.path}/$safe.m4a');
    file.writeAsBytesSync(List<int>.filled(300, 1));
    return file.path;
  }

  @override
  void dispose() {}
}

final class _PendingDownload {
  _PendingDownload(this.isCancelled, this.onProgress);

  final bool Function()? isCancelled;
  final void Function(ExternalDownloadProgress)? onProgress;
  final result = Completer<String>();
}
