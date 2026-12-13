import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/audio/media_kit_audio.dart';
import 'package:sone/src/equalizer.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/playback.dart';

void main() {
  group('EqualizerPrefs', () {
    test(
      'defaults to disabled flat 10-band curve and snaps to 0.5 dB steps',
      () {
        final defaults = EqualizerPrefs();
        expect(defaults.enabled, isFalse);
        expect(defaults.presetId, EqualizerPrefs.flatPresetId);
        expect(defaults.preampDb, 0.0);
        expect(defaults.bands.length, 10);
        expect(defaults.bands, everyElement(0.0));
        expect(defaults.buildMpvFilter(), '');

        expect(EqualizerPrefs.normalizeDb(4.24), 4.0);
        expect(EqualizerPrefs.normalizeDb(4.26), 4.5);
        expect(EqualizerPrefs.normalizeDb(-19.0), -12.0);
        expect(EqualizerPrefs.normalizeDb(99.0), 12.0);
        expect(EqualizerPrefs.normalizeDb(double.nan), 0.0);
        expect(EqualizerPrefs.normalizeDb(-0.0), 0.0);
      },
    );

    test(
      'supports 10-band, 5-band paired editing, presets, and custom presets',
      () {
        var prefs = EqualizerPrefs().setEnabled(true).selectPreset('bass');
        expect(prefs.presetId, 'bass');
        expect(prefs.preampDb, -2.5);
        expect(prefs.bands[0], 5.5);
        expect(prefs.bands[1], 4.5);
        // 5-band group 0 averages bands 0 & 1 (5.5 and 4.5 -> 5.0).
        expect(prefs.fiveBandValue(0), 5.0);

        // Editing a 5-band group updates both octave bands and clears presetId.
        prefs = prefs.withFiveBand(0, 7.0);
        expect(prefs.presetId, isNull);
        expect(prefs.bands[0], 7.0);
        expect(prefs.bands[1], 7.0);

        // Editing a single 10-band slider updates only that band.
        prefs = prefs.withBand(5, -3.5).withPreamp(-4.0);
        expect(prefs.bands[5], -3.5);
        expect(prefs.bands[4], 0.0);
        expect(prefs.preampDb, -4.0);

        // Save custom preset, then overwrite by case-insensitive name.
        prefs = prefs.saveCustomPreset('  Headphones  ');
        expect(prefs.customPresets.length, 1);
        final saved = prefs.customPresets.single;
        expect(saved.name, 'Headphones');
        expect(saved.isCustom, isTrue);
        expect(prefs.presetId, saved.id);

        prefs = prefs.withBand(9, 6.0).saveCustomPreset('headphones');
        expect(prefs.customPresets.length, 1);
        expect(prefs.customPresets.single.bands[9], 6.0);
        expect(prefs.presetId, prefs.customPresets.single.id);

        // Deleting active custom preset keeps curve but clears presetId.
        prefs = prefs.deleteCustomPreset(prefs.customPresets.single.id);
        expect(prefs.customPresets, isEmpty);
        expect(prefs.presetId, isNull);
        expect(prefs.bands[9], 6.0);

        prefs = prefs.reset();
        expect(prefs.presetId, EqualizerPrefs.flatPresetId);
        expect(prefs.preampDb, 0.0);
        expect(prefs.bands, everyElement(0.0));
      },
    );

    test(
      'buildMpvFilter emits labeled 10-band equalizer without lavfi volume',
      () {
        final flatEnabled = EqualizerPrefs().setEnabled(true);
        expect(
          flatEnabled.buildMpvFilter(),
          '@eq:lavfi=['
          'equalizer@b0=f=31:t=q:w=1.41:g=0.0,'
          'equalizer@b1=f=62:t=q:w=1.41:g=0.0,'
          'equalizer@b2=f=125:t=q:w=1.41:g=0.0,'
          'equalizer@b3=f=250:t=q:w=1.41:g=0.0,'
          'equalizer@b4=f=500:t=q:w=1.41:g=0.0,'
          'equalizer@b5=f=1000:t=q:w=1.41:g=0.0,'
          'equalizer@b6=f=2000:t=q:w=1.41:g=0.0,'
          'equalizer@b7=f=4000:t=q:w=1.41:g=0.0,'
          'equalizer@b8=f=8000:t=q:w=1.41:g=0.0,'
          'equalizer@b9=f=16000:t=q:w=1.41:g=0.0]',
        );

        final bass = flatEnabled.selectPreset('bass');
        final filter = bass.buildMpvFilter();
        expect(filter, isNot(contains('volume=')));
        expect(
          filter,
          '@eq:lavfi=['
          'equalizer@b0=f=31:t=q:w=1.41:g=5.5,'
          'equalizer@b1=f=62:t=q:w=1.41:g=4.5,'
          'equalizer@b2=f=125:t=q:w=1.41:g=3.0,'
          'equalizer@b3=f=250:t=q:w=1.41:g=1.0,'
          'equalizer@b4=f=500:t=q:w=1.41:g=0.0,'
          'equalizer@b5=f=1000:t=q:w=1.41:g=0.0,'
          'equalizer@b6=f=2000:t=q:w=1.41:g=0.0,'
          'equalizer@b7=f=4000:t=q:w=1.41:g=0.5,'
          'equalizer@b8=f=8000:t=q:w=1.41:g=1.0,'
          'equalizer@b9=f=16000:t=q:w=1.41:g=1.0]',
        );

        expect(bass.setEnabled(false).buildMpvFilter(), '');
      },
    );

    test(
      'combineVolumeGainDb applies active preamp alongside crossfade gain',
      () {
        final bassDisabled = EqualizerPrefs().selectPreset('bass');
        expect(MediaKitAudioEngine.combineVolumeGainDb(1.0, bassDisabled), 0.0);

        final bassEnabled = bassDisabled.setEnabled(true);
        expect(MediaKitAudioEngine.combineVolumeGainDb(1.0, bassEnabled), -2.5);
        expect(
          MediaKitAudioEngine.combineVolumeGainDb(0.5, bassEnabled),
          closeTo(-8.52, 0.05),
        );

        final boostedPreamp = bassEnabled.withPreamp(6.0);
        expect(
          MediaKitAudioEngine.combineVolumeGainDb(1.0, boostedPreamp),
          6.0,
        );
        expect(
          MediaKitAudioEngine.combineVolumeGainDb(0.0, boostedPreamp),
          -90.0,
        );
      },
    );

    test(
      'encode/decode roundtrips custom presets and handles malformed JSON',
      () {
        final original = EqualizerPrefs()
            .setEnabled(true)
            .withBand(0, 4.5)
            .withBand(9, -3.0)
            .withPreamp(-1.5)
            .saveCustomPreset('Night Club');
        final decoded = EqualizerPrefs.decode(original.encode());
        expect(decoded, original);

        expect(EqualizerPrefs.decode('not json'), EqualizerPrefs());
        expect(
          EqualizerPrefs.decode('{"presetId":"missing"}').presetId,
          isNull,
        );
      },
    );

    test('persists EqualizerPrefs and custom presets in SQLite', () async {
      final dir = Directory.systemTemp.createTempSync('sone_eq_db_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dbPath = '${dir.path}/local.sqlite';

      final savedPrefs = EqualizerPrefs()
          .setEnabled(true)
          .selectPreset('rock')
          .withBand(0, 6.5)
          .saveCustomPreset('Studio');

      final first = LocalLibraryController.openSync(databasePath: dbPath);
      expect(first.equalizerPrefs, EqualizerPrefs());
      await first.setEqualizerPrefs(savedPrefs);
      await first.close();

      final reopened = LocalLibraryController.openSync(databasePath: dbPath);
      addTearDown(reopened.close);
      expect(reopened.equalizerPrefs, savedPrefs);
    });
  });

  group('PlaybackController equalizer forwarding', () {
    test('forwards changed EqualizerPrefs to EqualizerAudioEngine', () async {
      final engine = _FakeEqAudio();
      final playback = PlaybackController(engine);
      addTearDown(playback.dispose);

      final bass = EqualizerPrefs().setEnabled(true).selectPreset('bass');
      playback.setEqualizer(bass);
      playback.setEqualizer(bass); // Deduplicated.
      await Future<void>.delayed(Duration.zero);

      expect(engine.received, [bass]);
      expect(playback.equalizer, bass);
    });
  });
}

final class _FakeEqAudio implements EqualizerAudioEngine {
  final _events = StreamController<AudioEvent>.broadcast(sync: true);
  final received = <EqualizerPrefs>[];

  @override
  Stream<AudioEvent> get events => _events.stream;

  @override
  Future<void> setEqualizer(EqualizerPrefs prefs) async {
    received.add(prefs);
  }

  @override
  Future<AudioProgress?> open(String localPath, int session) async =>
      AudioProgress(session, Duration.zero, const Duration(seconds: 10), true);

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> stop() async {}

  @override
  Future<Duration?> seek(Duration position) async => position;

  @override
  Future<void> setVolume(double volume) async {}

  @override
  void cancelPending() {}

  @override
  Future<void> dispose() => _events.close();
}
