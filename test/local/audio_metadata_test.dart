import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/audio_metadata.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('sone_audio_meta_');
    addTearDown(() => tempDir.delete(recursive: true));
  });

  test(
    'reads ID3v2 tags but derives duration from audio instead of TLEN',
    () async {
      final frames = BytesBuilder()
        ..add(
          _id3v2Frame('TIT2', [
            0x01,
            0xFF,
            0xFE,
            ...'Night Drive'.codeUnits.expand(
              (u) => [u & 0xFF, (u >> 8) & 0xFF],
            ),
          ]),
        )
        ..add(_id3v2Frame('TPE1', [0x00, ...latin1.encode('Neon Coast')]))
        ..add(_id3v2Frame('TALB', [0x03, ...utf8.encode('Городские огни')]))
        ..add(_id3v2Frame('TLEN', [0x00, ...ascii.encode('185000')]));

      final tagBytes = frames.takeBytes();
      final fileBytes = BytesBuilder()
        ..add(ascii.encode('ID3'))
        ..add([3, 0, 0])
        ..add(_synchsafe(tagBytes.length))
        ..add(tagBytes)
        ..add(_mp3Frames(38));

      final file = File('${tempDir.path}/track.mp3')
        ..writeAsBytesSync(fileBytes.takeBytes());

      final meta = await readAudioMetadata(file.path);
      expect(meta.title, 'Night Drive');
      expect(meta.artist, 'Neon Coast');
      expect(meta.album, 'Городские огни');
      expect(meta.duration, _mp3Duration(38));
    },
  );

  test('falls back to ID3v1 and counts complete MP3 CBR frames', () async {
    final id3v1 = Uint8List(128);
    id3v1.setAll(0, ascii.encode('TAG'));
    id3v1.setAll(3, latin1.encode('Old Song'));
    id3v1.setAll(33, latin1.encode('Classic Band'));
    id3v1.setAll(63, latin1.encode('Tape One'));

    final fileBytes = BytesBuilder()
      ..add(_mp3Frames(40))
      ..add(id3v1);

    final file = File('${tempDir.path}/fallback.mp3')
      ..writeAsBytesSync(fileBytes.takeBytes());

    final meta = await readAudioMetadata(file.path);
    expect(meta.title, 'Old Song');
    expect(meta.artist, 'Classic Band');
    expect(meta.album, 'Tape One');
    expect(meta.duration, _mp3Duration(40));
  });

  test(
    'counts VBR frames across buffers and rejects isolated sync markers',
    () async {
      final leading = Uint8List(8192);
      // An isolated MPEG2/8 kbps marker used to extrapolate the whole file at
      // this bitrate. A forged Xing count must not make it a valid stream.
      leading.setAll(0, [0xFF, 0xF3, 0x10, 0]);
      leading.setAll(21, ascii.encode('Xing'));
      leading.setAll(25, _u32BE(1));
      leading.setAll(29, _u32BE(1000000));
      final trailing = Uint8List(16000);
      trailing.setAll(100, [0xFF, 0xFB, 0x90, 0]);
      final bytes = BytesBuilder()..add(leading);
      for (var frame = 0; frame < 1500; frame++) {
        final audio = _mp3Frame(
          bitrateIndex: frame.isEven ? 5 : 14,
          padding: frame % 3 == 0,
        );
        // Sync-looking bytes inside payload must not be counted as extra frames.
        audio.setAll(100, [0xFF, 0xFB, 0x10, 0]);
        bytes.add(audio);
      }
      bytes.add(trailing);
      final file = File('${tempDir.path}/variable.mp3')
        ..writeAsBytesSync(bytes.takeBytes());

      expect((await readAudioMetadata(file.path)).duration, _mp3Duration(1500));
    },
  );

  test('ignores truncated frames and stale Xing counts', () async {
    final first = _mp3Frame();
    first.setAll(36, ascii.encode('Xing'));
    first.setAll(40, _u32BE(1));
    first.setAll(44, _u32BE(1000000));
    final bytes = BytesBuilder()
      ..add(first)
      ..add(_mp3Frames(3))
      ..add(Uint8List.sublistView(_mp3Frame(), 0, 100));
    final file = File('${tempDir.path}/truncated.mp3')
      ..writeAsBytesSync(bytes.takeBytes());

    expect((await readAudioMetadata(file.path)).duration, _mp3Duration(4));
  });

  test(
    'does not use TLEN or isolated headers without a valid frame chain',
    () async {
      final tag = _id3v2Frame('TLEN', [0, ...ascii.encode('9999999')]);
      final file = File('${tempDir.path}/not-a-stream.mp3')
        ..writeAsBytesSync([
          ...ascii.encode('ID3'),
          3,
          0,
          0,
          ..._synchsafe(tag.length),
          ...tag,
          ..._mp3Frame(),
          ...List<int>.filled(1000, 0),
        ]);

      expect((await readAudioMetadata(file.path)).duration, Duration.zero);
    },
  );

  for (final config in [
    (version: 3, mono: false, crc: false),
    (version: 3, mono: true, crc: true),
    (version: 2, mono: false, crc: true),
    (version: 0, mono: true, crc: false),
  ]) {
    test('reads validated Xing/LAME timing hints for $config', () async {
      final first = _mp3Frame(
        version: config.version,
        mono: config.mono,
        crc: config.crc,
        bitrateIndex: 14,
      );
      final sideInfo = config.version == 3
          ? (config.mono ? 17 : 32)
          : (config.mono ? 9 : 17);
      final xing = 4 + (config.crc ? 2 : 0) + sideInfo;
      first.setAll(xing, ascii.encode('Info'));
      first.setAll(xing + 4, _u32BE(15));
      first.setAll(xing + 8, _u32BE(10));
      final encoder = xing + 12 + 4 + 100 + 4;
      first.setAll(encoder, ascii.encode('LAME3.100'));
      const delay = 576;
      const padding = 100;
      first.setAll(encoder + 21, [
        delay >> 4,
        ((delay & 15) << 4) | (padding >> 8),
        padding & 255,
      ]);
      final bytes = BytesBuilder()..add(first);
      for (var i = 0; i < 10; i++) {
        bytes.add(
          _mp3Frame(
            version: config.version,
            mono: config.mono,
            crc: config.crc,
            bitrateIndex: i.isEven ? 8 : 12,
          ),
        );
      }
      final file = File('${tempDir.path}/gapless.mp3')
        ..writeAsBytesSync(bytes.takeBytes());
      final rate = config.version == 3
          ? 44100
          : config.version == 2
          ? 22050
          : 11025;
      final samples = 10 * (config.version == 3 ? 1152 : 576) - delay - padding;

      expect(
        (await readAudioMetadata(file.path)).duration,
        Duration(microseconds: samples * 1000000 ~/ rate),
      );
    });
  }

  test('detects MP4 named mp3 and preserves tags and artwork', () async {
    const png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    final mvhd = Uint8List(20)
      ..setAll(12, _u32BE(1000))
      ..setAll(16, _u32BE(380366));
    List<int> textTag(String type, String text) => _mp4Box(
      type,
      _mp4Box('data', [..._u32BE(1), ..._u32BE(0), ...utf8.encode(text)]),
    );
    final tags = [
      ...textTag('\u00A9nam', 'Container title'),
      ...textTag('\u00A9ART', 'Container artist'),
      ...textTag('\u00A9alb', 'Container album'),
      ..._mp4Box(
        'covr',
        _mp4Box('data', [..._u32BE(14), ..._u32BE(0), ...png]),
      ),
    ];
    final file = File('${tempDir.path}/audio (15).mp3')
      ..writeAsBytesSync([
        ..._mp4Box('ftyp', [...ascii.encode('M4A '), ..._u32BE(0)]),
        // Real files commonly put moov after mdat, outside the initial probe.
        ..._mp4Box('mdat', Uint8List(270000)),
        ..._mp4Box('moov', [
          ..._mp4Box('mvhd', mvhd),
          ..._mp4Box(
            'udta',
            _mp4Box('meta', [..._u32BE(0), ..._mp4Box('ilst', tags)]),
          ),
        ]),
      ]);

    final meta = await readAudioMetadata(file.path);
    expect(meta.duration, const Duration(milliseconds: 380366));
    expect(meta.title, 'Container title');
    expect(meta.artist, 'Container artist');
    expect(meta.album, 'Container album');
    expect(await readAudioArtwork(file.path), Uint8List.fromList(png));
  });

  test('reads FLAC STREAMINFO duration and Vorbis comments', () async {
    final streamInfo = Uint8List(34);
    // 44100 Hz (20 bits) + 2ch + 16bps + 441000 samples (10 seconds).
    const sampleRate = 44100;
    const totalSamples = 441000;
    streamInfo[10] = (sampleRate >> 12) & 0xFF;
    streamInfo[11] = (sampleRate >> 4) & 0xFF;
    streamInfo[12] = ((sampleRate & 0x0F) << 4) | 0x02;
    streamInfo[13] = 0xF0 | ((totalSamples >> 32) & 0x0F);
    streamInfo[14] = (totalSamples >> 24) & 0xFF;
    streamInfo[15] = (totalSamples >> 16) & 0xFF;
    streamInfo[16] = (totalSamples >> 8) & 0xFF;
    streamInfo[17] = totalSamples & 0xFF;

    final comments = _vorbisCommentBlock([
      'TITLE=Glass Harbor',
      'ARTIST=Soft Current',
      'ALBUM=Earth Tones',
    ]);

    final flac = BytesBuilder()
      ..add(ascii.encode('fLaC'))
      ..add(_flacBlockHeader(type: 0, isLast: false, length: streamInfo.length))
      ..add(streamInfo)
      ..add(_flacBlockHeader(type: 4, isLast: true, length: comments.length))
      ..add(comments);

    final file = File('${tempDir.path}/glass.flac')
      ..writeAsBytesSync(flac.takeBytes());

    final meta = await readAudioMetadata(file.path);
    expect(meta.title, 'Glass Harbor');
    expect(meta.artist, 'Soft Current');
    expect(meta.album, 'Earth Tones');
    expect(meta.duration, const Duration(seconds: 10));
  });

  test(
    'reads Opus granules before playback and preserves split tags and art',
    () async {
      const png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
      final mime = ascii.encode('image/png');
      final picture = [
        ..._u32BE(3),
        ..._u32BE(mime.length),
        ...mime,
        ..._u32BE(0),
        ..._u32BE(1),
        ..._u32BE(1),
        ..._u32BE(24),
        ..._u32BE(0),
        ..._u32BE(png.length),
        ...png,
      ];
      final comments = [
        ...ascii.encode('OpusTags'),
        ..._vorbisCommentBlock([
          'TITLE=Voice note',
          'ARTIST=Recorder',
          'ALBUM=Messages',
          'METADATA_BLOCK_PICTURE=${base64.encode(picture)}',
          'COMMENT=${List.filled(400, 'x').join()}',
        ]),
      ];
      final file = File('${tempDir.path}/audio_2026.ogg')
        ..writeAsBytesSync([
          ..._oggPage(_opusHead(), flags: 2),
          ..._oggPage(
            comments.sublist(0, 255),
            sequence: 1,
            granule: -1,
            laces: [255],
          ),
          ..._oggPage(comments.sublist(255), sequence: 2, flags: 1),
          ..._oggPage([0xF8], sequence: 3, granule: 4702392, flags: 4),
        ]);

      final meta = await readAudioMetadata(file.path);
      // ffprobe's 97.9665-second granule total includes 312 preskip samples.
      // Playback starts after those samples, at 97.96 seconds (always 48 kHz).
      expect(meta.duration, const Duration(microseconds: 97960000));
      expect(meta.title, 'Voice note');
      expect(meta.artist, 'Recorder');
      expect(meta.album, 'Messages');
      expect(await readAudioArtwork(file.path), Uint8List.fromList(png));
    },
  );

  test(
    'finds complete Ogg pages when the bounded tail starts inside payload',
    () async {
      final stream = BytesBuilder()..add(_oggPage(_opusHead(), flags: 2));
      for (var sequence = 1; sequence <= 8; sequence++) {
        final body = Uint8List(60000);
        // A plausible capture pattern in audio must not establish page sync.
        body.setAll(30000, ascii.encode('OggS'));
        stream.add(
          _oggPage(body, sequence: sequence, granule: sequence * 48000 + 312),
        );
      }
      stream.add(
        _oggPage(
          Uint8List(65024),
          sequence: 9,
          granule: 9 * 48000 + 312,
          flags: 4,
        ),
      );
      final file = File('${tempDir.path}/long.opus')
        ..writeAsBytesSync(stream.takeBytes());

      expect(
        (await readAudioMetadata(file.path)).duration,
        const Duration(seconds: 9),
      );
    },
  );

  test(
    'ignores corrupt, foreign, stale and incomplete Ogg tail pages',
    () async {
      final corrupt = _oggPage([0xF8], sequence: 3, granule: 48000 * 300 + 312)
        ..[27] ^= 1;
      final truncated = _oggPage(
        Uint8List(400),
        sequence: 4,
        granule: 48000 * 400 + 312,
        flags: 4,
      );
      final file = File('${tempDir.path}/partial.ogg')
        ..writeAsBytesSync([
          ..._oggPage(_opusHead(), flags: 2),
          ..._oggPage([0xF8], sequence: 1, granule: 48000 * 2 + 312),
          ..._oggPage([0xF8], sequence: 2, granule: -1),
          ...corrupt,
          ..._oggPage(
            [0xF8],
            serial: 999,
            sequence: 30,
            granule: 48000 * 300 + 312,
            flags: 4,
          ),
          ..._oggPage([0xF8], sequence: 1, granule: 48000 * 200 + 312),
          ...truncated.sublist(0, truncated.length - 1),
        ]);

      expect(
        (await readAudioMetadata(file.path)).duration,
        const Duration(seconds: 2),
      );
    },
  );

  test('uses the Vorbis identification rate and a 64-bit granule', () async {
    final identification = Uint8List(30)
      ..[0] = 1
      ..setAll(1, ascii.encode('vorbis'))
      ..[11] = 2
      ..setAll(12, _u32LE(44100))
      ..[28] = 0xB8
      ..[29] = 1;
    const granule = 0x100000000 + 22050;
    final file = File('${tempDir.path}/vorbis.ogg')
      ..writeAsBytesSync([
        ..._oggPage(identification, flags: 2),
        ..._oggPage([
          3,
          ...ascii.encode('vorbis'),
          ..._vorbisCommentBlock(['TITLE=Vorbis recording']),
          1,
        ], sequence: 1),
        ..._oggPage([0], sequence: 2, granule: granule, flags: 4),
      ]);

    final meta = await readAudioMetadata(file.path);
    expect(meta.title, 'Vorbis recording');
    expect(
      meta.duration,
      const Duration(microseconds: granule * 1000000 ~/ 44100),
    );
  });

  test(
    'returns zero for malformed headers and granules below Opus preskip',
    () async {
      final invalidVorbis = Uint8List(30)
        ..[0] = 1
        ..setAll(1, ascii.encode('vorbis'))
        ..[11] = 2
        ..[29] = 1;
      final cases = <List<int>>[
        [...ascii.encode('OggS'), ...Uint8List(22)],
        [
          ..._oggPage(_opusHead(), flags: 2),
          ..._oggPage([0xF8], sequence: 1, granule: 100, flags: 4),
        ],
        [
          ..._oggPage(invalidVorbis, flags: 2),
          ..._oggPage([0], sequence: 1, granule: 44100, flags: 4),
        ],
      ];
      for (var i = 0; i < cases.length; i++) {
        final file = File('${tempDir.path}/malformed_$i.ogg')
          ..writeAsBytesSync(cases[i]);
        expect((await readAudioMetadata(file.path)).duration, Duration.zero);
      }
    },
  );

  test(
    'reads WAV duration and falls back to Artist - Title filename',
    () async {
      final wav = BytesBuilder()
        ..add(ascii.encode('RIFF'))
        ..add(_u32LE(36 + 176400))
        ..add(ascii.encode('WAVE'))
        ..add(ascii.encode('fmt '))
        ..add(_u32LE(16))
        ..add([1, 0, 2, 0]) // PCM, 2 channels
        ..add(_u32LE(44100))
        ..add(_u32LE(176400)) // byteRate: 176400 bytes/sec
        ..add([4, 0, 16, 0])
        ..add(ascii.encode('data'))
        ..add(_u32LE(176400))
        ..add(List<int>.filled(64, 0));

      final file = File('${tempDir.path}/Harbor Lines - Low Tide.wav')
        ..writeAsBytesSync(wav.takeBytes());

      final meta = await readAudioMetadata(file.path);
      expect(meta.title, 'Low Tide');
      expect(meta.artist, 'Harbor Lines');
      expect(meta.album, '');
      expect(meta.duration, const Duration(seconds: 1));
      expect(await readAudioArtwork(file.path), isNull);
    },
  );

  test(
    'extracts embedded PNG artwork from MP3 APIC and FLAC PICTURE',
    () async {
      const samplePng = [
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
        0x00,
        0x00,
        0x00,
        0x0D,
        0x49,
        0x48,
        0x44,
        0x52,
      ];

      final apicPayload = [
        0x01, // UTF-16 description
        ...latin1.encode('image/png'),
        0x00,
        0x03, // front cover
        0xFF, 0xFE, 0x00, 0x00, // empty UTF-16 BOM + NUL terminator
        ...samplePng,
      ];
      final apicFrame = _id3v2Frame('APIC', apicPayload);
      final mp3 = BytesBuilder()
        ..add(ascii.encode('ID3'))
        ..add([3, 0, 0])
        ..add(_synchsafe(apicFrame.length))
        ..add(apicFrame);
      final mp3File = File('${tempDir.path}/cover.mp3')
        ..writeAsBytesSync(mp3.takeBytes());
      expect(
        await readAudioArtwork(mp3File.path),
        Uint8List.fromList(samplePng),
      );

      final mime = ascii.encode('image/png');
      final picBlock = BytesBuilder()
        ..add(_u32BE(3)) // front cover
        ..add(_u32BE(mime.length))
        ..add(mime)
        ..add(_u32BE(0)) // description length
        ..add(_u32BE(1))
        ..add(_u32BE(1))
        ..add(_u32BE(24))
        ..add(_u32BE(0))
        ..add(_u32BE(samplePng.length))
        ..add(samplePng);
      final picBytes = picBlock.takeBytes();
      final flac = BytesBuilder()
        ..add(ascii.encode('fLaC'))
        ..add(_flacBlockHeader(type: 6, isLast: true, length: picBytes.length))
        ..add(picBytes);
      final flacFile = File('${tempDir.path}/cover.flac')
        ..writeAsBytesSync(flac.takeBytes());
      expect(
        await readAudioArtwork(flacFile.path),
        Uint8List.fromList(samplePng),
      );
    },
  );
  for (final version in [2, 3, 4]) {
    for (final encoding in [0, 1, 2, 3]) {
      test(
        'ID3v2.$version encoding $encoding reads album artist fallback',
        () async {
          List<int> text(String value) => [
            encoding,
            if (encoding == 1) ...[0xFF, 0xFE],
            if (encoding == 0) ...latin1.encode(value),
            if (encoding == 3) ...utf8.encode(value),
            if (encoding == 1)
              ...value.codeUnits.expand((unit) => [unit & 255, unit >> 8]),
            if (encoding == 2)
              ...value.codeUnits.expand((unit) => [unit >> 8, unit & 255]),
          ];
          List<int> frame(String id, String value) {
            final payload = text(value);
            return [
              ...ascii.encode(id),
              if (version == 2) ...[
                payload.length >> 16,
                payload.length >> 8 & 255,
                payload.length & 255,
              ] else ...[
                ...(version == 4
                    ? _synchsafe(payload.length)
                    : _u32BE(payload.length)),
                0,
                0,
              ],
              ...payload,
            ];
          }

          final frames = [
            ...frame(version == 2 ? 'TT2' : 'TIT2', 'Tagged title'),
            ...frame(version == 2 ? 'TP2' : 'TPE2', 'Album Artist'),
            ...frame(version == 2 ? 'TP1' : 'TPE1', ' \u0000 '),
          ];
          final file = File('${tempDir.path}/id3-$version-$encoding.mp3')
            ..writeAsBytesSync([
              ...ascii.encode('ID3'),
              version,
              0,
              0,
              ..._synchsafe(frames.length),
              ...frames,
            ]);
          final metadata = await readAudioMetadata(file.path);
          expect(metadata.title, 'Tagged title');
          expect(metadata.artist, 'Album Artist');
        },
      );
    }
  }

  test(
    'ID3 track artist wins over album artist and custom author in any order',
    () async {
      final frames = [
        ..._id3v2Frame('TXXX', [3, ...utf8.encode('AUTHOR\u0000Writer')]),
        ..._id3v2Frame('TPE2', [3, ...utf8.encode('Album artist')]),
        ..._id3v2Frame('TPE1', [3, ...utf8.encode('Артист\u0000Guest')]),
        ..._id3v2Frame('TPE1', [3, 0]),
        ..._id3v2Frame('TCOM', [3, ...utf8.encode('Composer')]),
      ];
      final file = File('${tempDir.path}/artist.mp3')
        ..writeAsBytesSync([
          ...ascii.encode('ID3'),
          3,
          0,
          0,
          ..._synchsafe(frames.length),
          ...frames,
        ]);
      expect((await readAudioMetadata(file.path)).artist, 'Артист / Guest');
    },
  );

  test(
    'ID3v2.3 tag unsynchronisation and v2.4 frame unsynchronisation',
    () async {
      for (final version in [3, 4]) {
        final payload = [0, ...latin1.encode('AÿàB')];
        final stored = [0, 65, 255, 0, 224, 66];
        final frame = [
          ...ascii.encode('TPE1'),
          ...(version == 4
              ? _synchsafe(stored.length)
              : _u32BE(payload.length)),
          0,
          version == 4 ? 2 : 0,
          ...stored,
        ];
        final file = File('${tempDir.path}/unsync-$version.mp3')
          ..writeAsBytesSync([
            ...ascii.encode('ID3'),
            version,
            0,
            version == 3 ? 0x80 : 0,
            ..._synchsafe(frame.length),
            ...frame,
          ]);
        expect((await readAudioMetadata(file.path)).artist, 'AÿàB');
      }
    },
  );

  for (final extension in ['flac', 'ogg', 'opus']) {
    for (final artistKey in [
      'artist',
      'ARTISTS',
      'PERFORMER',
      'ALBUMARTIST',
      'album_artist',
      'Album Artist',
      'AUTHOR',
    ]) {
      test('$extension reads $artistKey independently of title', () async {
        final comments = _vorbisCommentBlock([
          'TITLE=Tagged title',
          '$artistKey=Музыкант',
          'ARTIST=',
        ]);
        final bytes = extension == 'flac'
            ? [
                ...ascii.encode('fLaC'),
                ..._flacBlockHeader(
                  type: 4,
                  isLast: true,
                  length: comments.length,
                ),
                ...comments,
              ]
            : [
                ..._oggPage(
                  extension == 'opus'
                      ? _opusHead()
                      : [
                          1,
                          ...ascii.encode('vorbis'),
                          ..._u32LE(0),
                          2,
                          ..._u32LE(44100),
                          ...List<int>.filled(12, 0),
                          0xB8,
                          1,
                        ],
                  flags: 2,
                ),
                ..._oggPage([
                  if (extension == 'opus')
                    ...ascii.encode('OpusTags')
                  else ...[
                    3,
                    ...ascii.encode('vorbis'),
                  ],
                  ...comments,
                ], sequence: 1),
              ];
        final file = File('${tempDir.path}/tags.$extension')
          ..writeAsBytesSync(bytes);
        final metadata = await readAudioMetadata(file.path);
        expect(metadata.title, 'Tagged title');
        expect(metadata.artist, 'Музыкант');
      });
    }
  }

  test('Vorbis tag precedence is semantic, not comment order', () async {
    for (final comments in [
      [
        'AUTHOR=Writer',
        'ALBUM_ARTIST=Album',
        'PERFORMER=Player',
        'ARTIST=Track',
      ],
      [
        'ARTIST=Track',
        'PERFORMER=Player',
        'ALBUMARTIST=Album',
        'AUTHOR=Writer',
      ],
    ]) {
      final block = _vorbisCommentBlock(comments);
      final file = File('${tempDir.path}/precedence.flac')
        ..writeAsBytesSync([
          ...ascii.encode('fLaC'),
          ..._flacBlockHeader(type: 4, isLast: true, length: block.length),
          ...block,
        ]);
      expect((await readAudioMetadata(file.path)).artist, 'Track');
    }
  });

  test(
    'FLAC skips large padding to reach comments beyond the initial read',
    () async {
      final comments = _vorbisCommentBlock(['ARTIST=After padding']);
      final file = File('${tempDir.path}/large.flac')
        ..writeAsBytesSync([
          ...ascii.encode('fLaC'),
          ..._flacBlockHeader(type: 1, isLast: false, length: 300000),
          ...List<int>.filled(300000, 0),
          ..._flacBlockHeader(type: 4, isLast: true, length: comments.length),
          ...comments,
        ]);
      expect((await readAudioMetadata(file.path)).artist, 'After padding');
    },
  );

  test(
    'WAV reads INFO and embedded ID3 after audio, including odd padding',
    () async {
      List<int> chunk(String id, List<int> body) => [
        ...ascii.encode(id),
        ..._u32LE(body.length),
        ...body,
        if (body.length.isOdd) 0,
      ];
      for (final id3 in [false, true]) {
        final frame = _id3v2Frame('TPE1', [3, ...utf8.encode('После аудио')]);
        final body = [
          ...ascii.encode('WAVE'),
          ...chunk('data', List<int>.filled(270001, 0)),
          if (id3)
            ...chunk('id3 ', [
              ...ascii.encode('ID3'),
              3,
              0,
              0,
              ..._synchsafe(frame.length),
              ...frame,
            ])
          else
            ...chunk('LIST', [
              ...ascii.encode('INFO'),
              ...chunk('INAM', [...utf8.encode('Tagged WAV'), 0]),
              ...chunk('IART', [...utf8.encode('После аудио'), 0]),
              ...chunk('IPRD', [...latin1.encode('Album'), 0]),
            ]),
        ];
        final file = File('${tempDir.path}/info-$id3.wav')
          ..writeAsBytesSync([
            ...ascii.encode('RIFF'),
            ..._u32LE(body.length),
            ...body,
          ]);
        expect((await readAudioMetadata(file.path)).artist, 'После аудио');
      }
    },
  );

  for (final key in ['\u00A9ART', 'aART', '\u00A9aut', '----', 'mdta']) {
    test('M4A reads artist key $key with tagged title', () async {
      List<int> data(String text) =>
          _mp4Box('data', [..._u32BE(1), ..._u32BE(0), ...utf8.encode(text)]);
      final artist = key == '----'
          ? _mp4Box('----', [
              ..._mp4Box('mean', [
                ..._u32BE(0),
                ...utf8.encode('com.apple.iTunes'),
              ]),
              ..._mp4Box('name', [..._u32BE(0), ...utf8.encode('AUTHOR')]),
              ...data('Автор'),
            ])
          : _mp4Box(
              key == 'mdta' ? '\u0000\u0000\u0000\u0001' : key,
              data('Автор'),
            );
      final mdtaKey = utf8.encode('com.apple.quicktime.artist');
      final file = File('${tempDir.path}/tagged.m4a')
        ..writeAsBytesSync([
          ..._mp4Box('ftyp', ascii.encode('M4A ')),
          ..._mp4Box(
            'moov',
            _mp4Box(
              'udta',
              _mp4Box('meta', [
                ..._u32BE(0),
                if (key == 'mdta')
                  ..._mp4Box('keys', [
                    ..._u32BE(0),
                    ..._u32BE(1),
                    ..._u32BE(8 + mdtaKey.length),
                    ...ascii.encode('mdta'),
                    ...mdtaKey,
                  ]),
                ..._mp4Box('ilst', [
                  ..._mp4Box('\u00A9nam', data('Tagged title')),
                  ...artist,
                ]),
              ]),
            ),
          ),
        ]);
      final metadata = await readAudioMetadata(file.path);
      expect(metadata.title, 'Tagged title');
      expect(metadata.artist, 'Автор');
    });
  }

  test(
    'raw AAC is honest about absent tags; ID3-prefixed AAC reads tags',
    () async {
      final raw = File('${tempDir.path}/raw.aac')
        ..writeAsBytesSync([0xFF, 0xF1, 0x50, 0x80, 0, 0xFF, 0xFC]);
      final plain = await readAudioMetadata(raw.path);
      expect(plain.artist, '');
      expect(plain.title, 'raw');
      expect(plain.duration, Duration.zero);
      final frame = _id3v2Frame('TPE1', [3, ...utf8.encode('AAC artist')]);
      final tagged = File('${tempDir.path}/tagged.aac')
        ..writeAsBytesSync([
          ...ascii.encode('ID3'),
          3,
          0,
          0,
          ..._synchsafe(frame.length),
          ...frame,
          ...raw.readAsBytesSync(),
        ]);
      expect((await readAudioMetadata(tagged.path)).artist, 'AAC artist');
      expect((await readAudioMetadata(tagged.path)).duration, Duration.zero);
    },
  );

  test(
    'filename artist fallback is independent of title and can be disabled',
    () async {
      final frame = _id3v2Frame('TIT2', [3, ...utf8.encode('Tagged title')]);
      final file = File('${tempDir.path}/Filename Artist - Filename Title.mp3')
        ..writeAsBytesSync([
          ...ascii.encode('ID3'),
          3,
          0,
          0,
          ..._synchsafe(frame.length),
          ...frame,
        ]);
      expect((await readAudioMetadata(file.path)).artist, 'Filename Artist');
      final taggedOnly = await readAudioMetadata(
        file.path,
        filenameFallback: false,
      );
      expect(taggedOnly.title, 'Tagged title');
      expect(taggedOnly.artist, '');
      final missing = await readAudioMetadata(
        '${tempDir.path}/missing.mp3',
        filenameFallback: false,
      );
      expect(missing.title, '');
      expect(missing.artist, '');
    },
  );
  test(
    'Opus reassembles large comment packets beyond the initial read',
    () async {
      final packet = [
        ...ascii.encode('OpusTags'),
        ..._vorbisCommentBlock([
          'COMMENT=${List.filled(280000, 'x').join()}',
          'AUTHOR=After long comment',
        ]),
      ];
      final pages = <int>[..._oggPage(_opusHead(), flags: 2)];
      var offset = 0;
      var sequence = 1;
      while (offset < packet.length) {
        final remaining = packet.length - offset;
        final length = remaining > 65025 ? 65025 : remaining;
        pages.addAll(
          _oggPage(
            packet.sublist(offset, offset + length),
            sequence: sequence++,
            flags: offset == 0 ? 0 : 1,
            granule: -1,
            laces: length == 65025 ? List.filled(255, 255) : null,
          ),
        );
        offset += length;
      }
      final file = File('${tempDir.path}/long.opus')..writeAsBytesSync(pages);
      expect((await readAudioMetadata(file.path)).artist, 'After long comment');
    },
  );

  test('composer alone never becomes a claimed performing artist', () async {
    final frame = _id3v2Frame('TCOM', [3, ...utf8.encode('Composer')]);
    final file = File('${tempDir.path}/composer.mp3')
      ..writeAsBytesSync([
        ...ascii.encode('ID3'),
        3,
        0,
        0,
        ..._synchsafe(frame.length),
        ...frame,
      ]);
    expect((await readAudioMetadata(file.path)).artist, '');
    final truncated = File('${tempDir.path}/truncated.flac')
      ..writeAsBytesSync([...ascii.encode('fLaC'), 0x84, 0, 1, 0, 0]);
    expect((await readAudioMetadata(truncated.path)).artist, '');
  });
  for (final key in ['AUTHOR', 'ALBUM_ARTIST', 'PERFORMER']) {
    test('ID3 custom $key fills missing performing attribution', () async {
      final frame = _id3v2Frame('TXXX', [3, ...utf8.encode('$key\u0000Автор')]);
      final file = File('${tempDir.path}/custom.mp3')
        ..writeAsBytesSync([
          ...ascii.encode('ID3'),
          3,
          0,
          0,
          ..._synchsafe(frame.length),
          ...frame,
        ]);
      expect((await readAudioMetadata(file.path)).artist, 'Автор');
    });
  }

  test(
    'preserves albumArtist separately and accumulates multiple Vorbis artists',
    () async {
      final comments = _vorbisCommentBlock([
        'TITLE=Collab Track',
        'ARTIST=Tyler, The Creator',
        'ARTIST=Kali Uchis',
        'ALBUM=IGOR',
        'ALBUMARTIST=Tyler, The Creator',
      ]);
      final flac = File('${tempDir.path}/multi_artist.flac')
        ..writeAsBytesSync([
          ...ascii.encode('fLaC'),
          ..._flacBlockHeader(type: 4, isLast: true, length: comments.length),
          ...comments,
        ]);

      final meta = await readAudioMetadata(flac.path);
      expect(meta.artist, 'Tyler, The Creator / Kali Uchis');
      expect(meta.artists, ['Tyler, The Creator', 'Kali Uchis']);
      expect(meta.albumArtist, 'Tyler, The Creator');

      final id3Frames = [
        ..._id3v2Frame('TIT2', [3, ...utf8.encode('Track')]),
        ..._id3v2Frame('TPE1', [3, ...utf8.encode('Artist A feat. Artist B')]),
        ..._id3v2Frame('TPE2', [3, ...utf8.encode('Artist A')]),
      ];
      final mp3 = File('${tempDir.path}/album_artist.mp3')
        ..writeAsBytesSync([
          ...ascii.encode('ID3'),
          3,
          0,
          0,
          ..._synchsafe(id3Frames.length),
          ...id3Frames,
        ]);
      final mp3Meta = await readAudioMetadata(mp3.path);
      expect(mp3Meta.artist, 'Artist A feat. Artist B');
      expect(mp3Meta.albumArtist, 'Artist A');
    },
  );
}

List<int> _synchsafe(int value) => [
  (value >> 21) & 0x7F,
  (value >> 14) & 0x7F,
  (value >> 7) & 0x7F,
  value & 0x7F,
];

List<int> _id3v2Frame(String id, List<int> payload) => [
  ...ascii.encode(id),
  (payload.length >> 24) & 0xFF,
  (payload.length >> 16) & 0xFF,
  (payload.length >> 8) & 0xFF,
  payload.length & 0xFF,
  0,
  0,
  ...payload,
];

List<int> _flacBlockHeader({
  required int type,
  required bool isLast,
  required int length,
}) => [
  (isLast ? 0x80 : 0) | (type & 0x7F),
  (length >> 16) & 0xFF,
  (length >> 8) & 0xFF,
  length & 0xFF,
];

List<int> _vorbisCommentBlock(List<String> comments) {
  final vendor = utf8.encode('sone-test');
  final builder = BytesBuilder()
    ..add(_u32LE(vendor.length))
    ..add(vendor)
    ..add(_u32LE(comments.length));
  for (final comment in comments) {
    final encoded = utf8.encode(comment);
    builder
      ..add(_u32LE(encoded.length))
      ..add(encoded);
  }
  return builder.takeBytes();
}

List<int> _u32LE(int v) => [
  v & 0xFF,
  (v >> 8) & 0xFF,
  (v >> 16) & 0xFF,
  (v >> 24) & 0xFF,
];

List<int> _u32BE(int v) => [
  (v >> 24) & 0xFF,
  (v >> 16) & 0xFF,
  (v >> 8) & 0xFF,
  v & 0xFF,
];

Uint8List _mp3Frame({
  int bitrateIndex = 9,
  int version = 3,
  bool mono = false,
  bool crc = false,
  bool padding = false,
}) {
  const mpeg1 = [
    0,
    32,
    40,
    48,
    56,
    64,
    80,
    96,
    112,
    128,
    160,
    192,
    224,
    256,
    320,
  ];
  const mpeg2 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160];
  final rate = version == 3
      ? 44100
      : version == 2
      ? 22050
      : 11025;
  final bitrate = (version == 3 ? mpeg1 : mpeg2)[bitrateIndex];
  final length =
      ((version == 3 ? 144000 : 72000) * bitrate) ~/ rate + (padding ? 1 : 0);
  return Uint8List(length)..setAll(0, [
    0xFF,
    0xE0 | (version << 3) | 2 | (crc ? 0 : 1),
    (bitrateIndex << 4) | (padding ? 2 : 0),
    mono ? 0xC0 : 0,
  ]);
}

Uint8List _mp3Frames(int count) {
  final bytes = BytesBuilder();
  for (var i = 0; i < count; i++) {
    bytes.add(_mp3Frame());
  }
  return bytes.takeBytes();
}

Duration _mp3Duration(int frames) =>
    Duration(microseconds: frames * 1152 * 1000000 ~/ 44100);

List<int> _mp4Box(String type, List<int> body) => [
  ..._u32BE(body.length + 8),
  ...latin1.encode(type),
  ...body,
];

List<int> _opusHead({int preSkip = 312}) => [
  ...ascii.encode('OpusHead'),
  1,
  1,
  preSkip & 0xFF,
  (preSkip >> 8) & 0xFF,
  ..._u32LE(16000), // Original input rate is not the Opus granule clock.
  0,
  0,
  0,
];

Uint8List _oggPage(
  List<int> body, {
  int serial = 73,
  int sequence = 0,
  int granule = 0,
  int flags = 0,
  List<int>? laces,
}) {
  final segments =
      laces ?? [...List.filled(body.length ~/ 255, 255), body.length % 255];
  assert(segments.length <= 255);
  final page = Uint8List.fromList([
    ...ascii.encode('OggS'),
    0,
    flags,
    ..._u32LE(granule),
    ..._u32LE(granule >> 32),
    ..._u32LE(serial),
    ..._u32LE(sequence),
    0,
    0,
    0,
    0,
    segments.length,
    ...segments,
    ...body,
  ]);
  // Independent bitwise CRC implementation keeps fixtures interoperable with
  // real Ogg readers instead of sharing the production lookup-table logic.
  var crc = 0;
  for (final byte in page) {
    crc ^= byte << 24;
    for (var bit = 0; bit < 8; bit++) {
      crc =
          ((crc << 1) ^ ((crc & 0x80000000) != 0 ? 0x04C11DB7 : 0)) &
          0xFFFFFFFF;
    }
  }
  page.setAll(22, _u32LE(crc));
  return page;
}
