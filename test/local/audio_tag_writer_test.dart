import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/audio_metadata.dart';
import 'package:sone/src/local/audio_tag_writer.dart';
import 'package:sone/src/local/duplicate_detector.dart';

void main() {
  late Directory tempDir;
  final pngCover = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNYrxwAAAKnASNW/O5MAAAAAElFTkSuQmCC',
  );
  final jpgCover = Uint8List.fromList([
    0xFF,
    0xD8,
    0xFF,
    0xE0,
    0x00,
    0x10,
    0x4A,
    0x46,
    0x49,
    0x46,
    0x00,
    0x01,
    0xFF,
    0xD9,
  ]);

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('sone_tag_writer_');
    addTearDown(() => tempDir.delete(recursive: true));
  });

  test(
    'writes UTF-16 ID3v2.3 tags and APIC cover into MP3 copy without changing original',
    () async {
      final oldFrames = BytesBuilder()
        ..add(_id3v2Frame('TIT2', [0x00, ...latin1.encode('Old Title')]))
        ..add(_id3v2Frame('TPE1', [0x00, ...latin1.encode('Old Artist')]))
        ..add(_id3v2Frame('TALB', [0x00, ...latin1.encode('Kept Album')]));
      final tagBytes = oldFrames.takeBytes();
      final sourceBytes = BytesBuilder()
        ..add(ascii.encode('ID3'))
        ..add([3, 0, 0])
        ..add(_synchsafe(tagBytes.length))
        ..add(tagBytes)
        ..add(_mp3Frames(16));

      final src = File('${tempDir.path}/src.mp3')
        ..writeAsBytesSync(sourceBytes.takeBytes());
      final dst = File('${tempDir.path}/dst.mp3');

      final sigBefore = await computeAudioContentSignature(src.path);
      final ok = await writeAudioTagsToFile(
        src.path,
        dst.path,
        title: 'Ночь у моря',
        artist: 'Кино & Друзья',
        artworkBytes: pngCover,
      );
      expect(ok, isTrue);

      // Original file stays completely untouched.
      expect((await readAudioMetadata(src.path)).title, 'Old Title');
      expect(await computeAudioContentSignature(src.path), sigBefore);

      final meta = await readAudioMetadata(dst.path);
      expect(meta.title, 'Ночь у моря');
      expect(meta.artist, 'Кино & Друзья');
      expect(meta.album, 'Kept Album');
      expect(meta.duration, greaterThan(Duration.zero));
      expect(await readAudioArtwork(dst.path), pngCover);
      expect(await computeAudioContentSignature(dst.path), sigBefore);

      // Stripping artwork removes APIC while preserving tags.
      final stripped = File('${tempDir.path}/stripped.mp3');
      expect(
        await writeAudioTagsToFile(
          dst.path,
          stripped.path,
          title: 'Без обложки',
          stripArtwork: true,
        ),
        isTrue,
      );
      expect((await readAudioMetadata(stripped.path)).title, 'Без обложки');
      expect(await readAudioArtwork(stripped.path), isNull);
    },
  );

  test('writes Vorbis comments and PICTURE block into FLAC copy', () async {
    final streamInfo = Uint8List(34)
      ..[10] = 0x0A
      ..[11] = 0xC4
      ..[12] = 0x40
      ..[15] = 0x02
      ..[16] = 0x00; // 44100 Hz, ~131072 samples
    final oldComment = _vorbisCommentBlock('test', [
      'TITLE=Before',
      'ARTIST=Someone',
      'ALBUM=Original LP',
    ]);
    final audioFrames = Uint8List.fromList(List<int>.filled(2048, 0xAA));
    final flacBytes = BytesBuilder()
      ..add(ascii.encode('fLaC'))
      ..add(_flacBlock(0, streamInfo, last: false))
      ..add(_flacBlock(4, oldComment, last: true))
      ..add(audioFrames);

    final src = File('${tempDir.path}/src.flac')
      ..writeAsBytesSync(flacBytes.takeBytes());
    final dst = File('${tempDir.path}/dst.flac');

    expect(
      await writeAudioTagsToFile(
        src.path,
        dst.path,
        title: 'Новый Трек',
        artist: 'Артист',
        artworkBytes: jpgCover,
      ),
      isTrue,
    );

    final meta = await readAudioMetadata(dst.path);
    expect(meta.title, 'Новый Трек');
    expect(meta.artist, 'Артист');
    expect(meta.album, 'Original LP');
    expect(meta.duration, greaterThan(Duration.zero));
    expect(await readAudioArtwork(dst.path), jpgCover);
  });

  test(
    'writes OpusTags and METADATA_BLOCK_PICTURE into Ogg Opus copy',
    () async {
      final opusHead = Uint8List(19)
        ..setAll(0, ascii.encode('OpusHead'))
        ..[8] = 1
        ..[9] = 2;
      final opusTags = Uint8List.fromList([
        ...ascii.encode('OpusTags'),
        ..._vorbisCommentBlock('opus', ['TITLE=Old Opus', 'ALBUM=Opus EP']),
      ]);
      final audioPacket = Uint8List.fromList(List<int>.filled(512, 0x33));

      final oggBytes = BytesBuilder()
        ..add(
          _oggPage(
            serial: 42,
            sequence: 0,
            granule: 0,
            flags: 0x02,
            packets: [opusHead],
          ),
        )
        ..add(
          _oggPage(serial: 42, sequence: 1, granule: 0, packets: [opusTags]),
        )
        ..add(
          _oggPage(
            serial: 42,
            sequence: 2,
            granule: 48000 * 3,
            packets: [audioPacket],
          ),
        );

      final src = File('${tempDir.path}/src.opus')
        ..writeAsBytesSync(oggBytes.takeBytes());
      final dst = File('${tempDir.path}/dst.opus');

      expect(
        await writeAudioTagsToFile(
          src.path,
          dst.path,
          title: 'Опус Ночи',
          artist: 'Синт',
          artworkBytes: pngCover,
        ),
        isTrue,
      );

      final meta = await readAudioMetadata(dst.path);
      expect(meta.title, 'Опус Ночи');
      expect(meta.artist, 'Синт');
      expect(meta.album, 'Opus EP');
      expect(meta.duration, const Duration(seconds: 3));
      expect(await readAudioArtwork(dst.path), pngCover);
    },
  );

  test(
    'writes Vorbis comments when comment and setup packets share an Ogg page',
    () async {
      final vorbisHead = Uint8List(30)
        ..[0] = 1
        ..setAll(1, ascii.encode('vorbis'))
        ..[11] = 2
        ..[12] = 0x44
        ..[13] =
            0xAC // 44100 Hz LE
        ..[29] = 1; // framing bit
      final vorbisComment = Uint8List.fromList([
        3,
        ...ascii.encode('vorbis'),
        ..._vorbisCommentBlock('libvorbis', ['TITLE=Shared']),
      ]);
      final vorbisSetup = Uint8List.fromList([
        5,
        ...ascii.encode('vorbis'),
        ...List<int>.filled(64, 0x55),
      ]);
      final audioPacket = Uint8List.fromList(List<int>.filled(256, 0x77));

      final oggBytes = BytesBuilder()
        ..add(
          _oggPage(
            serial: 7,
            sequence: 0,
            granule: 0,
            flags: 0x02,
            packets: [vorbisHead],
          ),
        )
        ..add(
          _oggPage(
            serial: 7,
            sequence: 1,
            granule: 0,
            packets: [vorbisComment, vorbisSetup],
          ),
        )
        ..add(
          _oggPage(
            serial: 7,
            sequence: 2,
            granule: 44100 * 2,
            packets: [audioPacket],
          ),
        );

      final src = File('${tempDir.path}/src.ogg')
        ..writeAsBytesSync(oggBytes.takeBytes());
      final dst = File('${tempDir.path}/dst.ogg');

      expect(
        await writeAudioTagsToFile(
          src.path,
          dst.path,
          title: 'Общий заголовок',
          artist: 'Воробей',
          artworkBytes: pngCover,
        ),
        isTrue,
      );

      final meta = await readAudioMetadata(dst.path);
      expect(meta.title, 'Общий заголовок');
      expect(meta.artist, 'Воробей');
      expect(meta.duration, const Duration(seconds: 2));
      expect(await readAudioArtwork(dst.path), pngCover);
    },
  );

  test(
    'writes MP4 ilst atoms and shifts stco chunk offsets when moov precedes mdat',
    () async {
      final ftyp = _mp4Box('ftyp', ascii.encode('M4A \x00\x00\x00\x00M4A '));
      final mvhd = _mp4Box(
        'mvhd',
        Uint8List(24)
          ..[15] = 1
          ..[19] = 10,
      );
      // Initial stco points into mdat right after ftyp + moov.
      final oldIlst = _mp4Box(
        'ilst',
        _mp4Box('\u00A9nam', _mp4DataAtom(1, utf8.encode('Old'))),
      );
      final oldMeta = _mp4Box(
        'meta',
        Uint8List.fromList([0, 0, 0, 0, ...oldIlst]),
      );
      final oldUdta = _mp4Box('udta', oldMeta);

      // Measure stco inside moov first so initial stco offset points at mdat payload.
      final dummyStco = _mp4Box(
        'stco',
        Uint8List.fromList([0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0]),
      );
      final dummyTrak = _mp4Box(
        'trak',
        _mp4Box('mdia', _mp4Box('minf', _mp4Box('stbl', dummyStco))),
      );
      final oldMoov = _mp4Box(
        'moov',
        Uint8List.fromList([...mvhd, ...dummyTrak, ...oldUdta]),
      );
      final initialMdatDataOffset = ftyp.length + oldMoov.length + 8;

      final realStcoBody = Uint8List(12)..[7] = 1;
      _writeU32BE(realStcoBody, 8, initialMdatDataOffset);
      final realTrak = _mp4Box(
        'trak',
        _mp4Box(
          'mdia',
          _mp4Box('minf', _mp4Box('stbl', _mp4Box('stco', realStcoBody))),
        ),
      );
      final realMoov = _mp4Box(
        'moov',
        Uint8List.fromList([...mvhd, ...realTrak, ...oldUdta]),
      );
      final mdat = _mp4Box(
        'mdat',
        Uint8List.fromList(List<int>.filled(128, 0x11)),
      );

      final src = File('${tempDir.path}/src.m4a')
        ..writeAsBytesSync([...ftyp, ...realMoov, ...mdat]);
      final dst = File('${tempDir.path}/dst.m4a');

      expect(
        await writeAudioTagsToFile(
          src.path,
          dst.path,
          title: 'Звук M4A',
          artist: 'Исполнитель',
          album: 'Альбом',
          artworkBytes: jpgCover,
        ),
        isTrue,
      );

      final meta = await readAudioMetadata(dst.path);
      expect(meta.title, 'Звук M4A');
      expect(meta.artist, 'Исполнитель');
      expect(meta.album, 'Альбом');
      expect(meta.duration, const Duration(seconds: 10));
      expect(await readAudioArtwork(dst.path), jpgCover);

      // Verify stco chunk offset shifted accurately to the moved mdat payload.
      final outBytes = dst.readAsBytesSync();
      final stcoPos = _indexOfAscii(outBytes, 'stco');
      expect(stcoPos, greaterThan(0));
      final newChunkOffset = _u32BE(outBytes, stcoPos + 12);
      final mdatPos = _indexOfAscii(outBytes, 'mdat');
      expect(newChunkOffset, mdatPos + 4);
    },
  );

  test('returns false cleanly for unsupported containers like WAV', () async {
    final wav = File('${tempDir.path}/src.wav')
      ..writeAsBytesSync([
        ...ascii.encode('RIFF'),
        36,
        0,
        0,
        0,
        ...ascii.encode('WAVEfmt '),
        16,
        0,
        0,
        0,
        1,
        0,
        2,
        0,
        0x44,
        0xAC,
        0,
        0,
        0x10,
        0xB1,
        2,
        0,
        4,
        0,
        16,
        0,
        ...ascii.encode('data'),
        0,
        0,
        0,
        0,
      ]);
    final dst = File('${tempDir.path}/dst.wav');
    expect(
      await writeAudioTagsToFile(wav.path, dst.path, title: 'Wave'),
      isFalse,
    );
    expect(dst.existsSync(), isFalse);
  });
}

Uint8List _id3v2Frame(String id, List<int> body) {
  final hdr = Uint8List(10);
  hdr.setAll(0, ascii.encode(id));
  _writeU32BE(hdr, 4, body.length);
  return Uint8List.fromList([...hdr, ...body]);
}

List<int> _synchsafe(int value) => [
  (value >> 21) & 0x7F,
  (value >> 14) & 0x7F,
  (value >> 7) & 0x7F,
  value & 0x7F,
];

Uint8List _mp3Frames(int count) {
  // Valid MPEG-1 Layer III 128kbps 44100Hz frame = 417 bytes.
  final frame = Uint8List(417)
    ..[0] = 0xFF
    ..[1] = 0xFB
    ..[2] = 0x90
    ..[3] = 0x00;
  final out = BytesBuilder();
  for (var i = 0; i < count; i++) {
    out.add(frame);
  }
  return out.takeBytes();
}

Uint8List _flacBlock(int type, Uint8List body, {required bool last}) {
  final hdr = Uint8List(4)
    ..[0] = (last ? 0x80 : 0x00) | type
    ..[1] = (body.length >> 16) & 0xFF
    ..[2] = (body.length >> 8) & 0xFF
    ..[3] = body.length & 0xFF;
  return Uint8List.fromList([...hdr, ...body]);
}

Uint8List _vorbisCommentBlock(String vendor, List<String> comments) {
  final out = BytesBuilder();
  final vb = utf8.encode(vendor);
  out.add(_u32LEBytes(vb.length));
  out.add(vb);
  out.add(_u32LEBytes(comments.length));
  for (final c in comments) {
    final cb = utf8.encode(c);
    out.add(_u32LEBytes(cb.length));
    out.add(cb);
  }
  return out.takeBytes();
}

Uint8List _oggPage({
  required int serial,
  required int sequence,
  required int granule,
  required List<Uint8List> packets,
  int flags = 0,
}) {
  final segs = <int>[];
  final payload = BytesBuilder();
  for (final p in packets) {
    var rem = p.length;
    while (rem >= 255) {
      segs.add(255);
      rem -= 255;
    }
    segs.add(rem);
    payload.add(p);
  }
  final body = payload.takeBytes();
  final hdr = Uint8List(27 + segs.length)
    ..setAll(0, ascii.encode('OggS'))
    ..[4] = 0
    ..[5] = flags;
  for (var i = 0; i < 8; i++) {
    hdr[6 + i] = (granule >> (i * 8)) & 0xFF;
  }
  hdr.setRange(14, 18, _u32LEBytes(serial));
  hdr.setRange(18, 22, _u32LEBytes(sequence));
  hdr[26] = segs.length;
  hdr.setRange(27, 27 + segs.length, segs);
  final page = Uint8List.fromList([...hdr, ...body]);
  var crc = 0;
  for (final b in page) {
    crc =
        ((crc << 8) ^ _testOggCrcTable[((crc >> 24) ^ b) & 0xFF]) & 0xFFFFFFFF;
  }
  page.setRange(22, 26, _u32LEBytes(crc));
  return page;
}

final _testOggCrcTable = (() {
  final table = Uint32List(256);
  for (var i = 0; i < 256; i++) {
    var crc = i << 24;
    for (var bit = 0; bit < 8; bit++) {
      crc =
          ((crc << 1) ^ ((crc & 0x80000000) != 0 ? 0x04C11DB7 : 0)) &
          0xFFFFFFFF;
    }
    table[i] = crc;
  }
  return table;
})();

Uint8List _mp4Box(String type, List<int> body) {
  final out = Uint8List(8 + body.length);
  _writeU32BE(out, 0, out.length);
  out.setAll(4, type.codeUnits);
  out.setRange(8, out.length, body);
  return out;
}

Uint8List _mp4DataAtom(int typeFlag, List<int> payload) {
  final body = Uint8List(16 + payload.length);
  _writeU32BE(body, 0, body.length);
  body.setAll(4, ascii.encode('data'));
  _writeU32BE(body, 8, typeFlag);
  body.setRange(16, body.length, payload);
  return body;
}

Uint8List _u32LEBytes(int value) => Uint8List(4)
  ..[0] = value & 0xFF
  ..[1] = (value >> 8) & 0xFF
  ..[2] = (value >> 16) & 0xFF
  ..[3] = (value >> 24) & 0xFF;

void _writeU32BE(Uint8List b, int o, int v) {
  b[o] = (v >> 24) & 0xFF;
  b[o + 1] = (v >> 16) & 0xFF;
  b[o + 2] = (v >> 8) & 0xFF;
  b[o + 3] = v & 0xFF;
}

int _u32BE(Uint8List b, int o) =>
    (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];

int _indexOfAscii(Uint8List bytes, String target) {
  final needle = ascii.encode(target);
  outer:
  for (var i = 0; i <= bytes.length - needle.length; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (bytes[i + j] != needle[j]) continue outer;
    }
    return i;
  }
  return -1;
}
