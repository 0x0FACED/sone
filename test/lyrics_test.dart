import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/lyrics.dart';

void main() {
  group('parseLrc', () {
    test('parses timestamps, repeated tags, inline word timing, and offset', () {
      const raw = '''
\uFEFF[ar:Harbor Lines]
[ti:Low Tide]
[offset:+500]
[00:01.00]
[00:10.50][01:02.25]First <00:10.80>line <00:11.20>here
[00:15.125]Second line
[00:20.00]
[00:21.00]
[00:25]Third line
[01:02:03.40]Hour format line
[01:03:00.00]
''';

      final parsed = parseLrc(raw, source: LyricsSource.sidecar);
      expect(parsed, isNotNull);
      expect(parsed!.source, LyricsSource.sidecar);
      expect(parsed.isSynced, isTrue);

      // Leading blank [00:01.00] and trailing blank [02:00.00] are dropped;
      // consecutive blanks [00:20.00] and [00:21.00] collapse into one pause;
      // positive offset +500ms shifts all timestamps earlier by 500ms.
      expect(parsed.syncedLines, [
        const LrcLine(
          timestamp: Duration(seconds: 10),
          text: 'First line here',
        ),
        const LrcLine(
          timestamp: Duration(seconds: 14, milliseconds: 625),
          text: 'Second line',
        ),
        const LrcLine(
          timestamp: Duration(seconds: 19, milliseconds: 500),
          text: '',
        ),
        const LrcLine(
          timestamp: Duration(seconds: 24, milliseconds: 500),
          text: 'Third line',
        ),
        const LrcLine(
          timestamp: Duration(minutes: 1, seconds: 1, milliseconds: 750),
          text: 'First line here',
        ),
        const LrcLine(
          timestamp: Duration(
            hours: 1,
            minutes: 2,
            seconds: 2,
            milliseconds: 900,
          ),
          text: 'Hour format line',
        ),
      ]);

      expect(
        parsed.plainText,
        'First line here\nSecond line\nThird line\nFirst line here\nHour format line',
      );
    });

    test('clamps shifted timestamps to zero when offset exceeds timestamp', () {
      final parsed = parseLrc('[offset:+2000]\n[00:01.20]Early vocal');
      expect(parsed, isNotNull);
      expect(parsed!.syncedLines.single.timestamp, Duration.zero);
    });

    test('falls back cleanly to plain lyrics when no LRC timestamps exist', () {
      final parsed = parseLrc('Line one\n\nLine two');
      expect(parsed, isNotNull);
      expect(parsed!.isSynced, isFalse);
      expect(parsed.hasText, isTrue);
      expect(parsed.plainText, 'Line one\n\nLine two');
    });

    test('returns null on empty content unless instrumental', () {
      expect(parseLrc('[ti:Title]\n   '), isNull);
      final instrumental = parseLrc('', isInstrumental: true);
      expect(instrumental, isNotNull);
      expect(instrumental!.isInstrumental, isTrue);
      expect(instrumental.hasText, isFalse);
    });
  });

  group('TrackLyrics.activeLineIndex', () {
    final lyrics = parseLrc('''
[00:05.00]Line 0
[00:10.00]Line 1
[00:10.00]Line 2
[00:20.00]Line 3
''')!;

    test(
      'binary search returns active line before, between, and on boundaries',
      () {
        expect(lyrics.activeLineIndex(const Duration(seconds: 2)), -1);
        expect(lyrics.activeLineIndex(const Duration(seconds: 5)), 0);
        expect(
          lyrics.activeLineIndex(const Duration(seconds: 9, milliseconds: 999)),
          0,
        );
        expect(lyrics.activeLineIndex(const Duration(seconds: 10)), 2);
        expect(lyrics.activeLineIndex(const Duration(seconds: 25)), 3);
        expect(lyrics.activeLineIndex(const Duration(seconds: 6)), 0);
      },
    );
  });

  group('combineTrackLyrics & demoTrackLyrics', () {
    test('combines syncedLrc with plainLyrics fallback', () {
      final combined = combineTrackLyrics(
        syncedLrc: '[00:04.00]Verse 1',
        plainLyrics: 'Verse 1\nVerse 2',
      );
      expect(combined, isNotNull);
      expect(combined!.syncedLines.length, 1);
      expect(combined.plainText, 'Verse 1\nVerse 2');
    });

    test('provides synced lyrics for demo fixture tracks', () {
      final demo = demoTrackLyrics(title: 'Low Tide', artist: 'Harbor Lines');
      expect(demo, isNotNull);
      expect(demo!.isSynced, isTrue);
      expect(demo.source, LyricsSource.demo);
      expect(
        demo.activeLineIndex(const Duration(seconds: 92)),
        greaterThanOrEqualTo(0),
      );
    });
  });
}
