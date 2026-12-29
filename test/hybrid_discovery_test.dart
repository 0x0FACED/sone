import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/discovery/hybrid_discovery.dart';
import 'package:sone/src/discovery/youtube_explode_discovery.dart';
import 'package:sone/src/discovery/yt_dlp_discovery.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart' as yt;

const _youtube = ExternalSearchSource.youtube;
const _clip = ExternalTrackResult(
  id: 'youtube:abcdefghijk',
  source: _youtube,
  title: 'Clip',
  artist: 'Author',
  duration: Duration(seconds: 10),
  webpageUrl: 'https://youtu.be/abcdefghijk',
);
const _unresolved = ExternalDiscoveryException(
  'Extraction failed',
  canFallback: true,
);

void main() {
  late _Source embedded;
  late _Source tool;
  late HybridDiscoveryClient client;

  setUp(() {
    embedded = _Source();
    tool = _Source();
    client = HybridDiscoveryClient(youtube: embedded, ytDlp: tool);
    addTearDown(client.dispose);
  });

  test(
    'a broken extractor can recover both search and preview through yt-dlp',
    () async {
      embedded.error = _unresolved;
      final results = await client.search('clip', source: _youtube);
      final dir = Directory.systemTemp.createTempSync('sone_hybrid_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = await client.downloadToDirectory(
        results.single,
        targetDirectory: dir,
        savePermanent: false,
      );
      expect(await File(file).readAsString(), 'preview');
      expect(embedded.searches, 1);
      expect(embedded.downloads, 1);
      expect(tool.searches, 1);
      expect(tool.downloads, 1);
    },
  );

  test(
    'missing fallback preserves the YouTube error and does not disable YouTube',
    () async {
      embedded.error = _unresolved;
      tool.error = const ExternalDiscoveryException(
        'missing',
        isMissingBinary: true,
      );
      await expectLater(
        client.search('clip', source: _youtube),
        throwsA(same(_unresolved)),
      );
      embedded.error = null;
      expect(await client.checkAvailable(source: _youtube), isTrue);
      expect(
        await client.checkAvailable(source: ExternalSearchSource.soundcloud),
        isFalse,
      );
      expect(
        (await client.search('clip', source: _youtube)).single.source,
        _youtube,
      );
    },
  );

  test(
    'no fallback for a valid empty result, invalid input or a cancelled request',
    () async {
      embedded.results = const [];
      expect(await client.search('nothing', source: _youtube), isEmpty);
      const invalid = ExternalDiscoveryException('Invalid link');
      embedded.error = invalid;
      await expectLater(
        client.search('bad', source: _youtube),
        throwsA(same(invalid)),
      );
      embedded.error = _unresolved;
      final gate = embedded.gate = Completer<void>();
      var cancelled = false;
      final pending = client.search(
        'old',
        source: _youtube,
        isCancelled: () => cancelled,
      );
      cancelled = true;
      gate.complete();
      await expectLater(pending, throwsA(same(_unresolved)));
      expect(tool.searches, 0);
    },
  );

  test('a local save failure does not start a second download', () async {
    const disk = ExternalDiscoveryException('Cannot write file');
    embedded.error = disk;
    await expectLater(
      client.downloadToDirectory(
        _clip,
        targetDirectory: Directory.systemTemp,
        savePermanent: true,
      ),
      throwsA(same(disk)),
    );
    expect(tool.downloads, 0);
  });

  test('no usable audio-only rendition is a recoverable extractor failure', () {
    expect(
      () => YoutubeExplodeDiscoveryClient.selectAudioStream(
        yt.StreamManifest(const []),
      ),
      throwsA(
        isA<ExternalDiscoveryException>().having(
          (e) => e.canFallback,
          'canFallback',
          isTrue,
        ),
      ),
    );
  });
}

class _Source extends Fake implements ExternalDiscoveryClient {
  ExternalDiscoveryException? error;
  List<ExternalTrackResult> results = const [_clip];
  Completer<void>? gate;
  int searches = 0;
  int downloads = 0;

  @override
  bool get isSupported => true;

  @override
  Future<bool> checkAvailable({
    required ExternalSearchSource source,
    String? customBinaryPath,
  }) async => error?.isMissingBinary != true;

  @override
  Future<List<ExternalTrackResult>> search(
    String query, {
    required ExternalSearchSource source,
    int limit = 15,
    String? customBinaryPath,
    Uri? proxyUri,
    bool Function()? isCancelled,
  }) async {
    searches++;
    await gate?.future;
    if (error case final failure?) throw failure;
    return results;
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
    downloads++;
    if (error case final failure?) throw failure;
    final file = File('${targetDirectory.path}/clip.m4a');
    await file.writeAsString(savePermanent ? 'saved' : 'preview');
    return file.path;
  }

  @override
  void dispose() {}
}
