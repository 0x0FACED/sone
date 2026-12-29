import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/shell/artwork.dart';

void main() {
  testWidgets('same-track artwork replaces cached misses and covers', (
    tester,
  ) async {
    final first = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNYrxwAAAKnASNW/O5MAAAAAElFTkSuQmCC',
    );
    final second = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGOQTFkPAAHGAS0DwaZrAAAAAElFTkSuQmCC',
    );
    final resolver = _ArtworkResolver();
    addTearDown(resolver.dispose);
    const track = (
      localPath: '/music/artwork-revision.mp3',
      title: 'Same title',
      artist: 'Same artist',
      album: '',
    );
    late BuildContext warmupContext;
    Widget view(Key key) => MaterialApp(
      home: TrackArtworkScope(
        notifier: resolver,
        child: Builder(
          builder: (context) {
            warmupContext = context;
            return Center(
              child: TrackArtwork(
                key: key,
                artwork: null,
                localPath: track.localPath,
                title: track.title,
                artist: track.artist,
                size: 40,
              ),
            );
          },
        ),
      ),
    );
    final cover = find.descendant(
      of: find.byType(TrackArtwork),
      matching: find.byType(Image),
    );
    ImageProvider displayedProvider() => tester.widget<Image>(cover).image;
    Uint8List displayedBytes() =>
        ((displayedProvider() as ResizeImage).imageProvider as MemoryImage)
            .bytes;

    await tester.pumpWidget(view(const ValueKey(1)));
    expect(cover, findsNothing);

    resolver.setCover(Future.value(first));
    await tester.pump();
    await tester.pump();
    expect(displayedBytes(), first);
    final firstProvider = displayedProvider();

    // A cover edit elsewhere can advance the revision without changing this
    // image. Revalidation should preserve the existing decoded provider.
    resolver.setCover(Future.value(Uint8List.fromList(first)));
    await tester.pump();
    await tester.pump();
    expect(displayedProvider(), same(firstProvider));

    // A warmup that started before the newer revision must not restore old art.
    final staleRead = Completer<Uint8List?>();
    resolver.setCover(staleRead.future);
    final warmup = prewarmTrackArtworkList(
      warmupContext,
      tracks: [track],
      size: 40,
      shouldContinue: () => true,
    );
    resolver.setCover(Future.value(second));
    await tester.pump();
    await tester.pump();
    expect(displayedBytes(), second);
    staleRead.complete(first);
    await warmup;
    await tester.pumpWidget(view(const ValueKey(2)));
    expect(displayedBytes(), second);

    resolver.setCover(null);
    await tester.pump();
    await tester.pump();
    expect(cover, findsNothing);
  });
}

final class _ArtworkResolver extends ChangeNotifier
    implements RemoteArtworkResolver {
  Future<Uint8List?>? _cover;
  int _revision = 0;

  void setCover(Future<Uint8List?>? cover) {
    _cover = cover;
    _revision++;
    notifyListeners();
  }

  @override
  int get artworkRevision => _revision;

  @override
  bool get remoteArtworkEnabled => false;

  @override
  bool hasCustomArtwork(String path) => _cover != null;

  @override
  bool isKnownNoEmbedded(String path) => true;

  @override
  void markEmbeddedResult(String path, {required bool hasEmbedded}) {}

  @override
  Future<Uint8List?> readCustomArtwork(String path) =>
      _cover ?? Future<Uint8List?>.value();

  @override
  Future<Uint8List?> readCachedRemoteArtwork({
    required String title,
    required String artist,
    required String album,
  }) async => null;

  @override
  Future<Uint8List?> resolveRemoteArtwork({
    required String title,
    required String artist,
    required String album,
    bool priority = false,
    bool Function()? isCancelled,
  }) async => null;
}
