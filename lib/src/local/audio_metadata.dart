import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

final class AudioMetadata {
  const AudioMetadata({
    required this.title,
    required this.artist,
    required this.album,
    required this.duration,
  });

  final String title;
  final String artist;
  final String album;
  final Duration duration;
}

const supportedAudioExtensions = <String>{
  '.mp3',
  '.flac',
  '.ogg',
  '.opus',
  '.m4a',
  '.aac',
  '.wav',
};

bool isSupportedAudioPath(String path) {
  final dot = path.lastIndexOf('.');
  if (dot < 0) return false;
  return supportedAudioExtensions.contains(path.substring(dot).toLowerCase());
}

const _maxMetadataBytes = 16 * 1024 * 1024;

/// Reads basic audio tags and duration directly from common container headers.
Future<AudioMetadata> readAudioMetadata(String path) async {
  final file = File(path);
  RandomAccessFile? handle;
  try {
    final length = await file.length();
    handle = await file.open();
    final header = await _readSlice(handle, 0, 256 * 1024);
    final ext = _extension(path);

    _ParsedTags? parsed;
    if (ext == '.mp3' || _startsWithAscii(header, 0, 'ID3')) {
      parsed = await _parseMp3(handle, header, length);
    } else if (ext == '.flac' || _startsWithAscii(header, 0, 'fLaC')) {
      parsed = await _parseFlac(handle, header);
    } else if (ext == '.ogg' ||
        ext == '.opus' ||
        _startsWithAscii(header, 0, 'OggS')) {
      parsed = _parseOgg(header);
    } else if (ext == '.m4a' ||
        ext == '.aac' ||
        _startsWithAscii(header, 4, 'ftyp')) {
      parsed = await _parseMp4(handle, header, length);
    } else if (ext == '.wav' || _startsWithAscii(header, 0, 'RIFF')) {
      parsed = _parseWav(header);
    }

    final fallback = _fallbackFromFilename(path);
    final title = _clean(parsed?.title ?? '');
    final artist = _clean(parsed?.artist ?? '');
    final album = _clean(parsed?.album ?? '');
    final duration = parsed?.duration ?? Duration.zero;
    return AudioMetadata(
      title: title.isEmpty ? fallback.title : title,
      artist: artist.isEmpty && title.isEmpty ? fallback.artist : artist,
      album: album,
      duration: duration < Duration.zero ? Duration.zero : duration,
    );
  } catch (_) {
    final fallback = _fallbackFromFilename(path);
    return AudioMetadata(
      title: fallback.title,
      artist: fallback.artist,
      album: '',
      duration: Duration.zero,
    );
  } finally {
    await handle?.close();
  }
}

/// Extracts an embedded cover image (JPEG/PNG/WebP/GIF) from an audio file.
Future<Uint8List?> readAudioArtwork(String path) async {
  final file = File(path);
  RandomAccessFile? handle;
  try {
    final length = await file.length();
    if (length < 16) return null;
    handle = await file.open();
    final head = await _readSlice(handle, 0, 256 * 1024);
    final ext = _extension(path);

    Uint8List? bytes;
    if (ext == '.mp3' || _startsWithAscii(head, 0, 'ID3')) {
      bytes = await _readMp3Artwork(handle, head);
    } else if (ext == '.flac' || _startsWithAscii(head, 0, 'fLaC')) {
      bytes = await _readFlacArtwork(handle, head);
    } else if (ext == '.ogg' ||
        ext == '.opus' ||
        _startsWithAscii(head, 0, 'OggS')) {
      final probe = length > head.length && length <= 2 * 1024 * 1024
          ? await _readSlice(handle, 0, length)
          : head;
      bytes = _readOggArtwork(probe);
    } else if (ext == '.m4a' ||
        ext == '.aac' ||
        _startsWithAscii(head, 4, 'ftyp')) {
      bytes = await _readMp4Artwork(handle, head, length);
    }
    return bytes != null && _looksLikeImage(bytes) ? bytes : null;
  } catch (_) {
    return null;
  } finally {
    await handle?.close();
  }
}

final class _ParsedTags {
  String title = '';
  String artist = '';
  String album = '';
  Duration duration = Duration.zero;
}

Future<Uint8List> _readSlice(
  RandomAccessFile file,
  int offset,
  int maxBytes,
) async {
  await file.setPosition(offset);
  return file.read(maxBytes);
}

String _extension(String path) {
  final dot = path.lastIndexOf('.');
  return dot < 0 ? '' : path.substring(dot).toLowerCase();
}

({String title, String artist}) _fallbackFromFilename(String path) {
  final slash = path.lastIndexOf(Platform.pathSeparator);
  final slashUnix = path.lastIndexOf('/');
  final sep = slash > slashUnix ? slash : slashUnix;
  final name = sep < 0 ? path : path.substring(sep + 1);
  final dot = name.lastIndexOf('.');
  final stem = (dot > 0 ? name.substring(0, dot) : name).trim();
  final separator = stem.indexOf(' - ');
  if (separator > 0 && separator + 3 < stem.length) {
    final artist = stem.substring(0, separator).trim();
    final title = stem.substring(separator + 3).trim();
    if (artist.isNotEmpty && title.isNotEmpty) {
      return (title: title, artist: artist);
    }
  }
  return (title: stem, artist: '');
}

String _clean(String value) => value.replaceAll('\u0000', '').trim();

bool _startsWithAscii(Uint8List bytes, int offset, String ascii) {
  if (offset < 0 || offset + ascii.length > bytes.length) return false;
  for (var i = 0; i < ascii.length; i++) {
    if (bytes[offset + i] != ascii.codeUnitAt(i)) return false;
  }
  return true;
}

int _u24BE(Uint8List b, int o) => (b[o] << 16) | (b[o + 1] << 8) | b[o + 2];
int _u32BE(Uint8List b, int o) =>
    (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];
int _u32LE(Uint8List b, int o) =>
    b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);
int _u64BE(Uint8List b, int o) => (_u32BE(b, o) << 32) | _u32BE(b, o + 4);
int _synchsafe32(Uint8List b, int o) =>
    ((b[o] & 0x7F) << 21) |
    ((b[o + 1] & 0x7F) << 14) |
    ((b[o + 2] & 0x7F) << 7) |
    (b[o + 3] & 0x7F);

Future<_ParsedTags> _parseMp3(
  RandomAccessFile handle,
  Uint8List head,
  int fileLength,
) async {
  final tags = _ParsedTags();
  var audioStart = 0;

  if (_startsWithAscii(head, 0, 'ID3') && head.length >= 10) {
    final version = head[3];
    final flags = head[5];
    final tagSize = _synchsafe32(head, 6);
    audioStart = 10 + tagSize;
    final totalTagBytes = 10 + tagSize;
    final tagBytes = totalTagBytes <= head.length
        ? head
        : await _readSlice(handle, 0, totalTagBytes.clamp(10, 4 * 1024 * 1024));
    _readId3v2Frames(tagBytes, version, flags, totalTagBytes, tags);
  }

  if ((tags.title.isEmpty || tags.artist.isEmpty || tags.album.isEmpty) &&
      fileLength >= 128) {
    final tail = await _readSlice(handle, fileLength - 128, 128);
    if (_startsWithAscii(tail, 0, 'TAG') && tail.length == 128) {
      if (tags.title.isEmpty) tags.title = _decodeLatin1(tail, 3, 30);
      if (tags.artist.isEmpty) tags.artist = _decodeLatin1(tail, 33, 30);
      if (tags.album.isEmpty) tags.album = _decodeLatin1(tail, 63, 30);
    }
  }

  if (tags.duration == Duration.zero && audioStart < fileLength) {
    final probe = audioStart + 4096 <= head.length
        ? head.sublist(audioStart)
        : await _readSlice(handle, audioStart, 16 * 1024);
    tags.duration = _estimateMp3Duration(probe, fileLength - audioStart);
  }
  return tags;
}

void _readId3v2Frames(
  Uint8List bytes,
  int version,
  int flags,
  int tagEnd,
  _ParsedTags out,
) {
  final limit = tagEnd < bytes.length ? tagEnd : bytes.length;
  var pos = 10;
  // Extended header (ID3v2.3 / v2.4).
  if ((flags & 0x40) != 0 && pos + 4 <= limit) {
    final extSize = version == 4
        ? _synchsafe32(bytes, pos)
        : _u32BE(bytes, pos);
    pos += version == 4 ? extSize : 4 + extSize;
  }

  final isV2 = version == 2;
  final headerSize = isV2 ? 6 : 10;
  while (pos + headerSize <= limit) {
    if (bytes[pos] == 0) break;
    final id = String.fromCharCodes(bytes, pos, pos + (isV2 ? 3 : 4));
    final size = isV2
        ? _u24BE(bytes, pos + 3)
        : version == 4
        ? _synchsafe32(bytes, pos + 4)
        : _u32BE(bytes, pos + 4);
    pos += headerSize;
    if (size <= 0 || pos + size > limit) break;

    final payload = bytes.sublist(pos, pos + size);
    pos += size;

    switch (id) {
      case 'TIT2' || 'TT2':
        out.title = _decodeId3Text(payload);
      case 'TPE1' || 'TP1':
        out.artist = _decodeId3Text(payload);
      case 'TALB' || 'TAL':
        out.album = _decodeId3Text(payload);
      case 'TLEN' || 'TLE':
        final ms = int.tryParse(_decodeId3Text(payload).trim());
        if (ms != null && ms > 0) out.duration = Duration(milliseconds: ms);
    }
  }
}

String _decodeId3Text(Uint8List payload) {
  if (payload.isEmpty) return '';
  final encoding = payload[0];
  final data = payload.sublist(1);
  return switch (encoding) {
    0 => _decodeLatin1(data, 0, data.length),
    1 => _decodeUtf16Bom(data),
    2 => _decodeUtf16(data, bigEndian: true),
    3 => utf8.decode(data, allowMalformed: true),
    _ => utf8.decode(payload, allowMalformed: true),
  };
}

String _decodeLatin1(Uint8List bytes, int start, int length) {
  final end = (start + length).clamp(start, bytes.length);
  var realEnd = start;
  while (realEnd < end && bytes[realEnd] != 0) {
    realEnd++;
  }
  return latin1.decode(bytes.sublist(start, realEnd)).trim();
}

String _decodeUtf16Bom(Uint8List bytes) {
  if (bytes.length < 2) return '';
  final bigEndian = bytes[0] == 0xFE && bytes[1] == 0xFF;
  final littleEndian = bytes[0] == 0xFF && bytes[1] == 0xFE;
  final start = bigEndian || littleEndian ? 2 : 0;
  return _decodeUtf16(bytes.sublist(start), bigEndian: bigEndian);
}

String _decodeUtf16(Uint8List bytes, {required bool bigEndian}) {
  final units = <int>[];
  for (var i = 0; i + 1 < bytes.length; i += 2) {
    final code = bigEndian
        ? (bytes[i] << 8) | bytes[i + 1]
        : bytes[i] | (bytes[i + 1] << 8);
    if (code == 0) break;
    units.add(code);
  }
  return String.fromCharCodes(units).trim();
}

Duration _estimateMp3Duration(Uint8List probe, int audioBytes) {
  const bitratesMpeg1L3 = [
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
    0,
  ];
  const bitratesMpeg2L3 = [
    0,
    8,
    16,
    24,
    32,
    40,
    48,
    56,
    64,
    80,
    96,
    112,
    128,
    144,
    160,
    0,
  ];
  const sampleRatesMpeg1 = [44100, 48000, 32000, 0];
  const sampleRatesMpeg2 = [22050, 24000, 16000, 0];
  const sampleRatesMpeg25 = [11025, 12000, 8000, 0];

  for (var i = 0; i + 4 <= probe.length; i++) {
    if (probe[i] != 0xFF || (probe[i + 1] & 0xE0) != 0xE0) continue;
    final b1 = probe[i + 1];
    final b2 = probe[i + 2];
    final b3 = probe[i + 3];
    final versionId = (b1 >> 3) & 0x03;
    final layer = (b1 >> 1) & 0x03;
    final bitrateIdx = (b2 >> 4) & 0x0F;
    final rateIdx = (b2 >> 2) & 0x03;
    if (versionId == 1 ||
        layer != 1 ||
        bitrateIdx == 0 ||
        bitrateIdx == 15 ||
        rateIdx == 3) {
      continue;
    }
    final isMpeg1 = versionId == 3;
    final bitrateKbps = isMpeg1
        ? bitratesMpeg1L3[bitrateIdx]
        : bitratesMpeg2L3[bitrateIdx];
    final sampleRate = switch (versionId) {
      3 => sampleRatesMpeg1[rateIdx],
      2 => sampleRatesMpeg2[rateIdx],
      0 => sampleRatesMpeg25[rateIdx],
      _ => 0,
    };
    if (bitrateKbps <= 0 || sampleRate <= 0) continue;

    final channelMode = (b3 >> 6) & 0x03;
    final sideInfo = isMpeg1
        ? (channelMode == 3 ? 17 : 32)
        : (channelMode == 3 ? 9 : 17);
    final xingOffset = i + 4 + sideInfo;
    if (xingOffset + 12 <= probe.length &&
        (_startsWithAscii(probe, xingOffset, 'Xing') ||
            _startsWithAscii(probe, xingOffset, 'Info'))) {
      final xingFlags = _u32BE(probe, xingOffset + 4);
      if ((xingFlags & 0x01) != 0 && xingOffset + 12 <= probe.length) {
        final frames = _u32BE(probe, xingOffset + 8);
        final samplesPerFrame = isMpeg1 ? 1152 : 576;
        if (frames > 0) {
          final ms = (frames * samplesPerFrame * 1000) ~/ sampleRate;
          return Duration(milliseconds: ms);
        }
      }
    }

    final vbriOffset = i + 4 + 32;
    if (vbriOffset + 18 <= probe.length &&
        _startsWithAscii(probe, vbriOffset, 'VBRI')) {
      final frames = _u32BE(probe, vbriOffset + 14);
      final samplesPerFrame = isMpeg1 ? 1152 : 576;
      if (frames > 0) {
        final ms = (frames * samplesPerFrame * 1000) ~/ sampleRate;
        return Duration(milliseconds: ms);
      }
    }

    final seconds = (audioBytes * 8) / (bitrateKbps * 1000);
    return Duration(milliseconds: (seconds * 1000).round());
  }
  return Duration.zero;
}

Future<_ParsedTags> _parseFlac(RandomAccessFile handle, Uint8List head) async {
  final tags = _ParsedTags();
  if (!_startsWithAscii(head, 0, 'fLaC')) return tags;

  var bytes = head;
  var pos = 4;
  while (pos + 4 <= bytes.length) {
    final header = bytes[pos];
    final isLast = (header & 0x80) != 0;
    final type = header & 0x7F;
    final length = _u24BE(bytes, pos + 1);
    pos += 4;
    if (pos + length > bytes.length && pos + length <= 2 * 1024 * 1024) {
      bytes = await _readSlice(handle, 0, pos + length);
    }
    if (pos + length > bytes.length) break;

    if (type == 0 && length >= 18) {
      final sampleRate =
          (bytes[pos + 10] << 12) |
          (bytes[pos + 11] << 4) |
          (bytes[pos + 12] >> 4);
      final totalSamples =
          ((bytes[pos + 13] & 0x0F) << 32) | _u32BE(bytes, pos + 14);
      if (sampleRate > 0 && totalSamples > 0) {
        tags.duration = Duration(
          milliseconds: (totalSamples * 1000) ~/ sampleRate,
        );
      }
    } else if (type == 4) {
      _readVorbisComments(bytes.sublist(pos, pos + length), 0, tags);
    }
    pos += length;
    if (isLast) break;
  }
  return tags;
}

_ParsedTags _parseOgg(Uint8List bytes) {
  final tags = _ParsedTags();
  var offset = 0;
  while (offset + 27 <= bytes.length) {
    if (!_startsWithAscii(bytes, offset, 'OggS')) break;
    final segments = bytes[offset + 26];
    final tableStart = offset + 27;
    if (tableStart + segments > bytes.length) break;
    var packetLen = 0;
    for (var i = 0; i < segments; i++) {
      packetLen += bytes[tableStart + i];
    }
    final dataStart = tableStart + segments;
    if (dataStart + packetLen > bytes.length) break;

    if (packetLen > 7 && _startsWithAscii(bytes, dataStart + 1, 'vorbis')) {
      if (bytes[dataStart] == 3) {
        _readVorbisComments(
          bytes.sublist(dataStart + 7, dataStart + packetLen),
          0,
          tags,
        );
        break;
      }
    } else if (packetLen > 8 &&
        _startsWithAscii(bytes, dataStart, 'OpusTags')) {
      _readVorbisComments(
        bytes.sublist(dataStart + 8, dataStart + packetLen),
        0,
        tags,
      );
      break;
    }
    offset = dataStart + packetLen;
  }
  return tags;
}

void _readVorbisComments(Uint8List data, int offset, _ParsedTags out) {
  if (offset + 4 > data.length) return;
  final vendorLen = _u32LE(data, offset);
  var pos = offset + 4 + vendorLen;
  if (pos + 4 > data.length || vendorLen < 0) return;
  final count = _u32LE(data, pos);
  pos += 4;
  for (var i = 0; i < count && pos + 4 <= data.length; i++) {
    final len = _u32LE(data, pos);
    pos += 4;
    if (len < 0 || pos + len > data.length) break;
    final comment = utf8.decode(
      data.sublist(pos, pos + len),
      allowMalformed: true,
    );
    pos += len;
    final eq = comment.indexOf('=');
    if (eq <= 0) continue;
    final key = comment.substring(0, eq).toUpperCase();
    final value = comment.substring(eq + 1).trim();
    switch (key) {
      case 'TITLE':
        if (out.title.isEmpty) out.title = value;
      case 'ARTIST':
        if (out.artist.isEmpty) out.artist = value;
      case 'ALBUM':
        if (out.album.isEmpty) out.album = value;
    }
  }
}

_ParsedTags _parseWav(Uint8List bytes) {
  final tags = _ParsedTags();
  if (!_startsWithAscii(bytes, 0, 'RIFF') ||
      !_startsWithAscii(bytes, 8, 'WAVE')) {
    return tags;
  }
  var byteRate = 0;
  var dataSize = 0;
  var pos = 12;
  while (pos + 8 <= bytes.length) {
    final id = String.fromCharCodes(bytes, pos, pos + 4);
    final size = _u32LE(bytes, pos + 4);
    pos += 8;
    if (id == 'fmt ' && size >= 16 && pos + 16 <= bytes.length) {
      byteRate = _u32LE(bytes, pos + 8);
    } else if (id == 'data') {
      dataSize = size;
    }
    if (pos + size > bytes.length) break;
    pos += size + (size.isOdd ? 1 : 0);
  }
  if (byteRate > 0 && dataSize > 0) {
    tags.duration = Duration(milliseconds: (dataSize * 1000) ~/ byteRate);
  }
  return tags;
}

Future<_ParsedTags> _parseMp4(
  RandomAccessFile handle,
  Uint8List head,
  int fileLength,
) async {
  final tags = _ParsedTags();
  if (!_startsWithAscii(head, 4, 'ftyp')) return tags;

  var offset = 0;
  while (offset + 8 <= fileLength) {
    final boxHeader = offset + 16 <= head.length
        ? head.sublist(offset, offset + 16)
        : await _readSlice(handle, offset, 16);
    if (boxHeader.length < 8) break;
    var size = _u32BE(boxHeader, 0);
    final type = String.fromCharCodes(boxHeader, 4, 8);
    var headerLen = 8;
    if (size == 1 && boxHeader.length >= 16) {
      size = _u64BE(boxHeader, 8);
      headerLen = 16;
    } else if (size == 0) {
      size = fileLength - offset;
    }
    if (size < headerLen) break;

    if (type == 'moov' && size <= 4 * 1024 * 1024) {
      final moov = offset + size <= head.length
          ? head.sublist(offset + headerLen, offset + size)
          : await _readSlice(handle, offset + headerLen, size - headerLen);
      _walkMp4Boxes(moov, 0, moov.length, tags);
      break;
    }
    offset += size;
  }
  return tags;
}

void _walkMp4Boxes(Uint8List bytes, int start, int end, _ParsedTags out) {
  var pos = start;
  while (pos + 8 <= end) {
    var size = _u32BE(bytes, pos);
    final type = String.fromCharCodes(bytes, pos + 4, pos + 8);
    var header = 8;
    if (size == 1 && pos + 16 <= end) {
      size = _u64BE(bytes, pos + 8);
      header = 16;
    } else if (size == 0) {
      size = end - pos;
    }
    if (size < header || pos + size > end) break;

    final bodyStart = pos + header;
    final bodyEnd = pos + size;
    switch (type) {
      case 'mvhd':
        if (bodyStart + 20 <= bodyEnd) {
          final version = bytes[bodyStart];
          if (version == 0 && bodyStart + 20 <= bodyEnd) {
            final timescale = _u32BE(bytes, bodyStart + 12);
            final units = _u32BE(bytes, bodyStart + 16);
            if (timescale > 0 && units > 0) {
              out.duration = Duration(
                milliseconds: (units * 1000) ~/ timescale,
              );
            }
          } else if (version == 1 && bodyStart + 32 <= bodyEnd) {
            final timescale = _u32BE(bytes, bodyStart + 20);
            final units = _u64BE(bytes, bodyStart + 24);
            if (timescale > 0 && units > 0) {
              out.duration = Duration(
                milliseconds: (units * 1000) ~/ timescale,
              );
            }
          }
        }
      case 'udta' || 'ilst':
        _walkMp4Boxes(bytes, bodyStart, bodyEnd, out);
      case 'meta':
        if (bodyStart + 4 <= bodyEnd) {
          _walkMp4Boxes(bytes, bodyStart + 4, bodyEnd, out);
        }
      case '\u00A9nam' || '\u00A9ART' || '\u00A9alb':
        final text = _readMp4DataText(bytes, bodyStart, bodyEnd);
        if (text.isNotEmpty) {
          if (type == '\u00A9nam') out.title = text;
          if (type == '\u00A9ART') out.artist = text;
          if (type == '\u00A9alb') out.album = text;
        }
    }
    pos = bodyEnd;
  }
}

String _readMp4DataText(Uint8List bytes, int start, int end) {
  var pos = start;
  while (pos + 8 <= end) {
    final size = _u32BE(bytes, pos);
    final type = String.fromCharCodes(bytes, pos + 4, pos + 8);
    if (size < 8 || pos + size > end) break;
    if (type == 'data' && pos + 16 <= pos + size) {
      return utf8
          .decode(bytes.sublist(pos + 16, pos + size), allowMalformed: true)
          .trim();
    }
    pos += size;
  }
  return '';
}

Future<Uint8List?> _readMp3Artwork(
  RandomAccessFile handle,
  Uint8List head,
) async {
  if (!_startsWithAscii(head, 0, 'ID3') || head.length < 10) return null;
  final version = head[3];
  final tagFlags = head[5];
  final tagSize = _synchsafe32(head, 6);
  final totalTagBytes = (10 + tagSize).clamp(10, _maxMetadataBytes);
  final bytes = totalTagBytes <= head.length
      ? head
      : await _readSlice(handle, 0, totalTagBytes);
  final limit = totalTagBytes < bytes.length ? totalTagBytes : bytes.length;

  var pos = 10;
  final tagUnsync = (tagFlags & 0x80) != 0;
  if ((tagFlags & 0x40) != 0 && pos + 4 <= limit) {
    final extSize = version == 4
        ? _synchsafe32(bytes, pos)
        : _u32BE(bytes, pos);
    pos += version == 4 ? extSize : 4 + extSize;
  }

  final isV2 = version == 2;
  final headerSize = isV2 ? 6 : 10;
  Uint8List? fallback;

  while (pos + headerSize <= limit) {
    if (bytes[pos] == 0) break;
    final id = String.fromCharCodes(bytes, pos, pos + (isV2 ? 3 : 4));
    final size = isV2
        ? _u24BE(bytes, pos + 3)
        : version == 4
        ? _synchsafe32(bytes, pos + 4)
        : _u32BE(bytes, pos + 4);
    final frameFlags = isV2 ? 0 : bytes[pos + 9];
    pos += headerSize;
    if (size <= 0 || pos + size > limit) break;

    var payload = bytes.sublist(pos, pos + size);
    pos += size;

    if (id != 'APIC' && id != 'PIC') continue;
    if (!isV2 &&
        version == 4 &&
        (frameFlags & 0x01) != 0 &&
        payload.length > 4) {
      // Data length indicator precedes frame data when flag bit 0 is set.
      payload = payload.sublist(4);
    }
    if (tagUnsync || (version == 4 && (frameFlags & 0x02) != 0)) {
      payload = _removeUnsync(payload);
    }
    final parsed = _extractId3Picture(payload, legacyPic: isV2);
    if (parsed == null) continue;
    if (parsed.type == 3) return parsed.bytes;
    fallback ??= parsed.bytes;
  }
  return fallback;
}

({int type, Uint8List bytes})? _extractId3Picture(
  Uint8List payload, {
  required bool legacyPic,
}) {
  if (payload.length < 4) return null;
  final encoding = payload[0];
  var cursor = 1;
  if (legacyPic) {
    if (cursor + 3 > payload.length) return null;
    final fmt = String.fromCharCodes(payload, cursor, cursor + 3);
    if (fmt == '-->') return null;
    cursor += 3;
  } else {
    final mimeEnd = payload.indexOf(0, cursor);
    if (mimeEnd < 0) return null;
    final mime = latin1.decode(payload.sublist(cursor, mimeEnd));
    if (mime == '-->') return null;
    cursor = mimeEnd + 1;
  }
  if (cursor >= payload.length) return null;
  final pictureType = payload[cursor++];
  cursor = _skipId3String(payload, cursor, encoding);
  if (cursor < 0 || cursor >= payload.length) return null;
  final image = payload.sublist(cursor);
  if (!_looksLikeImage(image)) return null;
  return (type: pictureType, bytes: image);
}

int _skipId3String(Uint8List bytes, int start, int encoding) {
  if (encoding == 1 || encoding == 2) {
    var i = start;
    while (i + 1 < bytes.length) {
      if (bytes[i] == 0 && bytes[i + 1] == 0) return i + 2;
      i += 2;
    }
    return -1;
  }
  final nul = bytes.indexOf(0, start);
  return nul < 0 ? -1 : nul + 1;
}

Uint8List _removeUnsync(Uint8List bytes) {
  final out = BytesBuilder(copy: false);
  for (var i = 0; i < bytes.length; i++) {
    out.addByte(bytes[i]);
    if (bytes[i] == 0xFF && i + 1 < bytes.length && bytes[i + 1] == 0x00) {
      i++;
    }
  }
  return out.takeBytes();
}

Future<Uint8List?> _readFlacArtwork(
  RandomAccessFile handle,
  Uint8List head,
) async {
  if (!_startsWithAscii(head, 0, 'fLaC')) return null;
  var bytes = head;
  var pos = 4;
  Uint8List? fallback;

  while (pos + 4 <= bytes.length) {
    final header = bytes[pos];
    final isLast = (header & 0x80) != 0;
    final type = header & 0x7F;
    final length = _u24BE(bytes, pos + 1);
    pos += 4;
    if (length < 0 || pos + length > _maxMetadataBytes) break;
    if (pos + length > bytes.length) {
      bytes = await _readSlice(handle, 0, pos + length);
    }
    if (pos + length > bytes.length) break;

    if (type == 6) {
      final pic = _parseFlacPicture(bytes.sublist(pos, pos + length));
      if (pic != null) {
        if (pic.type == 3) return pic.bytes;
        fallback ??= pic.bytes;
      }
    }
    pos += length;
    if (isLast) break;
  }
  return fallback;
}

Uint8List? _readOggArtwork(Uint8List bytes) {
  var offset = 0;
  while (offset + 27 <= bytes.length) {
    if (!_startsWithAscii(bytes, offset, 'OggS')) break;
    final segments = bytes[offset + 26];
    final tableStart = offset + 27;
    if (tableStart + segments > bytes.length) break;
    var packetLen = 0;
    for (var i = 0; i < segments; i++) {
      packetLen += bytes[tableStart + i];
    }
    final dataStart = tableStart + segments;
    if (dataStart + packetLen > bytes.length) break;

    Uint8List? commentBlock;
    if (packetLen > 7 &&
        _startsWithAscii(bytes, dataStart + 1, 'vorbis') &&
        bytes[dataStart] == 3) {
      commentBlock = bytes.sublist(dataStart + 7, dataStart + packetLen);
    } else if (packetLen > 8 &&
        _startsWithAscii(bytes, dataStart, 'OpusTags')) {
      commentBlock = bytes.sublist(dataStart + 8, dataStart + packetLen);
    }
    if (commentBlock != null) {
      return _findOggPictureComment(commentBlock);
    }
    offset = dataStart + packetLen;
  }
  return null;
}

Uint8List? _findOggPictureComment(Uint8List data) {
  if (data.length < 8) return null;
  final vendorLen = _u32LE(data, 0);
  var pos = 4 + vendorLen;
  if (vendorLen < 0 || pos + 4 > data.length) return null;
  final count = _u32LE(data, pos);
  pos += 4;
  for (var i = 0; i < count && pos + 4 <= data.length; i++) {
    final len = _u32LE(data, pos);
    pos += 4;
    if (len < 0 || pos + len > data.length) break;
    final entry = utf8.decode(
      data.sublist(pos, pos + len),
      allowMalformed: true,
    );
    pos += len;
    if (entry.toUpperCase().startsWith('METADATA_BLOCK_PICTURE=')) {
      final raw = entry.substring('METADATA_BLOCK_PICTURE='.length).trim();
      try {
        final decoded = base64.decode(raw);
        final pic = _parseFlacPicture(decoded);
        if (pic != null) return pic.bytes;
      } on FormatException {
        // Ignore malformed base64 picture block.
      }
    }
  }
  return null;
}

({int type, Uint8List bytes})? _parseFlacPicture(Uint8List block) {
  if (block.length < 32) return null;
  final pictureType = _u32BE(block, 0);
  final mimeLen = _u32BE(block, 4);
  var cursor = 8 + mimeLen;
  if (mimeLen < 0 || cursor + 4 > block.length) return null;
  final descLen = _u32BE(block, cursor);
  cursor += 4 + descLen + 16; // description + width/height/depth/colors
  if (descLen < 0 || cursor + 4 > block.length) return null;
  final dataLen = _u32BE(block, cursor);
  cursor += 4;
  if (dataLen <= 0 || cursor + dataLen > block.length) return null;
  final image = block.sublist(cursor, cursor + dataLen);
  return _looksLikeImage(image) ? (type: pictureType, bytes: image) : null;
}

Future<Uint8List?> _readMp4Artwork(
  RandomAccessFile handle,
  Uint8List head,
  int fileLength,
) async {
  if (!_startsWithAscii(head, 4, 'ftyp')) return null;
  var offset = 0;
  while (offset + 8 <= fileLength) {
    final boxHeader = offset + 16 <= head.length
        ? head.sublist(offset, offset + 16)
        : await _readSlice(handle, offset, 16);
    if (boxHeader.length < 8) break;
    var size = _u32BE(boxHeader, 0);
    final type = String.fromCharCodes(boxHeader, 4, 8);
    var headerLen = 8;
    if (size == 1 && boxHeader.length >= 16) {
      size = _u64BE(boxHeader, 8);
      headerLen = 16;
    } else if (size == 0) {
      size = fileLength - offset;
    }
    if (size < headerLen) break;

    if (type == 'moov' && size <= _maxMetadataBytes) {
      final moov = offset + size <= head.length
          ? head.sublist(offset + headerLen, offset + size)
          : await _readSlice(handle, offset + headerLen, size - headerLen);
      return _findMp4Cover(moov, 0, moov.length);
    }
    offset += size;
  }
  return null;
}

Uint8List? _findMp4Cover(Uint8List bytes, int start, int end) {
  var pos = start;
  while (pos + 8 <= end) {
    var size = _u32BE(bytes, pos);
    final type = String.fromCharCodes(bytes, pos + 4, pos + 8);
    var header = 8;
    if (size == 1 && pos + 16 <= end) {
      size = _u64BE(bytes, pos + 8);
      header = 16;
    } else if (size == 0) {
      size = end - pos;
    }
    if (size < header || pos + size > end) break;

    final bodyStart = pos + header;
    final bodyEnd = pos + size;
    switch (type) {
      case 'udta' || 'ilst':
        final found = _findMp4Cover(bytes, bodyStart, bodyEnd);
        if (found != null) return found;
      case 'meta':
        if (bodyStart + 4 <= bodyEnd) {
          final found = _findMp4Cover(bytes, bodyStart + 4, bodyEnd);
          if (found != null) return found;
        }
      case 'covr':
        var dataPos = bodyStart;
        while (dataPos + 8 <= bodyEnd) {
          final dSize = _u32BE(bytes, dataPos);
          final dType = String.fromCharCodes(bytes, dataPos + 4, dataPos + 8);
          if (dSize < 8 || dataPos + dSize > bodyEnd) break;
          if (dType == 'data' && dataPos + 16 < dataPos + dSize) {
            final image = bytes.sublist(dataPos + 16, dataPos + dSize);
            if (_looksLikeImage(image)) return image;
          }
          dataPos += dSize;
        }
    }
    pos = bodyEnd;
  }
  return null;
}

bool _looksLikeImage(Uint8List bytes) {
  if (bytes.length < 8) return false;
  if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) {
    return true; // JPEG
  }
  if (bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47) {
    return true; // PNG
  }
  if (_startsWithAscii(bytes, 0, 'GIF8')) return true;
  if (_startsWithAscii(bytes, 0, 'RIFF') &&
      bytes.length >= 12 &&
      _startsWithAscii(bytes, 8, 'WEBP')) {
    return true;
  }
  return false;
}
