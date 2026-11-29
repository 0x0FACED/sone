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

  test('reads ID3v2.3 UTF-16 and Latin-1 tags plus TLEN duration', () async {
    final frames = BytesBuilder()
      ..add(
        _id3v2Frame('TIT2', [
          0x01,
          0xFF,
          0xFE,
          ...'Night Drive'.codeUnits.expand((u) => [u & 0xFF, (u >> 8) & 0xFF]),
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
      ..add(List<int>.filled(64, 0));

    final file = File('${tempDir.path}/track.mp3')
      ..writeAsBytesSync(fileBytes.takeBytes());

    final meta = await readAudioMetadata(file.path);
    expect(meta.title, 'Night Drive');
    expect(meta.artist, 'Neon Coast');
    expect(meta.album, 'Городские огни');
    expect(meta.duration, const Duration(seconds: 185));
  });

  test('falls back to ID3v1 and estimates MP3 CBR duration', () async {
    final id3v1 = Uint8List(128);
    id3v1.setAll(0, ascii.encode('TAG'));
    id3v1.setAll(3, latin1.encode('Old Song'));
    id3v1.setAll(33, latin1.encode('Classic Band'));
    id3v1.setAll(63, latin1.encode('Tape One'));

    // MPEG1 Layer III, 128 kbps (bitrateIdx=9 -> 0x90), 44100 Hz (rateIdx=0).
    const mpegHeader = [0xFF, 0xFB, 0x90, 0x00];
    const audioPayloadSize = 16000; // 128 kbps = 16000 bytes/sec => 1 second.
    final fileBytes = BytesBuilder()
      ..add(mpegHeader)
      ..add(List<int>.filled(audioPayloadSize - mpegHeader.length, 0))
      ..add(id3v1);

    final file = File('${tempDir.path}/fallback.mp3')
      ..writeAsBytesSync(fileBytes.takeBytes());

    final meta = await readAudioMetadata(file.path);
    expect(meta.title, 'Old Song');
    expect(meta.artist, 'Classic Band');
    expect(meta.album, 'Tape One');
    expect(meta.duration.inMilliseconds, inInclusiveRange(980, 1020));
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
