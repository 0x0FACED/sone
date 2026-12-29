import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

final class AudioMetadata {
  const AudioMetadata({
    required this.title,
    required this.artist,
    required this.album,
    required this.duration,
    this.albumArtist = '',
    this.artists = const [],
  });

  final String title;
  final String artist;
  final String album;
  final Duration duration;
  final String albumArtist;
  final List<String> artists;
}

const supportedAudioExtensions = <String>{
  '.mp3',
  '.flac',
  '.ogg',
  '.opus',
  '.weba',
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

/// Reads basic audio tags and duration without playback, including Ogg granules.
Future<AudioMetadata> readAudioMetadata(
  String path, {
  bool filenameFallback = true,
}) async {
  final file = File(path);
  RandomAccessFile? handle;
  try {
    final length = await file.length();
    handle = await file.open();
    final header = await _readSlice(handle, 0, 256 * 1024);
    final format = _detectAudioFormat(header, path);

    _ParsedTags? parsed;
    if (format == _AudioFormat.mp3) {
      parsed = await _parseMp3(handle, header, length);
    } else if (format == _AudioFormat.flac) {
      parsed = await _parseFlac(handle, header, length);
    } else if (format == _AudioFormat.ogg) {
      parsed = await _parseOgg(handle, header, length);
    } else if (format == _AudioFormat.mp4) {
      parsed = await _parseMp4(handle, header, length);
    } else if (format == _AudioFormat.wav) {
      parsed = await _parseWav(handle, header, length);
    }

    final fallback = filenameFallback
        ? _fallbackFromFilename(path)
        : (title: '', artist: '');
    final title = _clean(parsed?.title ?? '');
    final artist = _clean(parsed?.artist ?? '');
    final album = _clean(parsed?.album ?? '');
    final albumArtist = _clean(parsed?.albumArtist ?? '');
    final artists = artist.isNotEmpty && parsed != null
        ? parsed.artists
        : const <String>[];
    final duration = parsed?.duration ?? Duration.zero;
    return AudioMetadata(
      title: title.isEmpty ? fallback.title : title,
      artist: artist.isEmpty ? fallback.artist : artist,
      album: album,
      albumArtist: albumArtist,
      artists: artists,
      duration: duration < Duration.zero ? Duration.zero : duration,
    );
  } catch (_) {
    final fallback = filenameFallback
        ? _fallbackFromFilename(path)
        : (title: '', artist: '');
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
    final format = _detectAudioFormat(head, path);

    Uint8List? bytes;
    if (format == _AudioFormat.mp3) {
      bytes = await _readMp3Artwork(handle, head);
    } else if (format == _AudioFormat.flac) {
      bytes = await _readFlacArtwork(handle, head);
    } else if (format == _AudioFormat.ogg) {
      final probe = length > head.length && length <= 2 * 1024 * 1024
          ? await _readSlice(handle, 0, length)
          : head;
      bytes = _readOggArtwork(probe);
    } else if (format == _AudioFormat.mp4) {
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
  final List<String> _artistParts = [];
  int _artistPriority = 0;
  String albumArtist = '';
  int _albumArtistPriority = 0;

  String get artist => _artistParts.join(' / ');
  List<String> get artists =>
      _artistParts.length > 1 ? List.unmodifiable(_artistParts) : const [];

  void setArtist(String value, int priority) {
    final parts = _cleanParts(value);
    if (parts.isEmpty) return;
    if (priority > _artistPriority) {
      _artistParts
        ..clear()
        ..addAll(parts);
      _artistPriority = priority;
    } else if (priority == _artistPriority) {
      for (final part in parts) {
        if (!_artistParts.contains(part)) {
          _artistParts.add(part);
        }
      }
    }
  }

  void setAlbumArtist(String value, int priority) {
    final cleaned = _clean(value);
    if (cleaned.isNotEmpty && priority > _albumArtistPriority) {
      albumArtist = cleaned;
      _albumArtistPriority = priority;
    }
    setArtist(value, 2);
  }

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

enum _AudioFormat { mp3, flac, ogg, mp4, wav, unknown }

_AudioFormat _detectAudioFormat(Uint8List head, String path) {
  // Container signatures take precedence over potentially incorrect filenames.
  if (_startsWithAscii(head, 4, 'ftyp')) return _AudioFormat.mp4;
  if (_startsWithAscii(head, 0, 'fLaC')) return _AudioFormat.flac;
  if (_startsWithAscii(head, 0, 'OggS')) return _AudioFormat.ogg;
  if (_startsWithAscii(head, 0, 'RIFF') && _startsWithAscii(head, 8, 'WAVE')) {
    return _AudioFormat.wav;
  }
  if (_startsWithAscii(head, 0, 'ID3')) return _AudioFormat.mp3;
  return switch (_extension(path)) {
    '.mp3' => _AudioFormat.mp3,
    '.flac' => _AudioFormat.flac,
    '.ogg' || '.opus' => _AudioFormat.ogg,
    '.m4a' || '.aac' => _AudioFormat.mp4,
    '.wav' => _AudioFormat.wav,
    _ => _AudioFormat.unknown,
  };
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

List<String> _cleanParts(String value) => value
    .split('\u0000')
    .map((part) => part.trim())
    .where((part) => part.isNotEmpty)
    .toList(growable: false);

String _clean(String value) => _cleanParts(value).join(' / ');

// A track performer wins over album-level attribution, then explicit author.
// Composer alone is not evidence that the composer performs the recording.
void _readNamedTag(String key, String value, _ParsedTags out) {
  final normalized = key.trim().toUpperCase().replaceAll(RegExp(r'[_ -]'), '');
  final text = _clean(value);
  if (text.isEmpty) return;
  switch (normalized) {
    case 'TITLE':
      if (out.title.isEmpty) out.title = text;
    case 'ARTIST' || 'ARTISTS':
      out.setArtist(value, 4);
    case 'PERFORMER':
      out.setArtist(value, 3);
    case 'ALBUMARTIST' || 'ALBUMARTISTS':
      out.setAlbumArtist(value, 2);
    case 'AUTHOR':
      out.setArtist(value, 1);
    case 'ALBUM':
      if (out.album.isEmpty) out.album = text;
  }
}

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
    if (version == 4 && (flags & 0x10) != 0) audioStart += 10;
    final totalTagBytes = 10 + tagSize;
    final tagBytes = totalTagBytes <= head.length
        ? head
        : await _readSlice(
            handle,
            0,
            totalTagBytes.clamp(10, _maxMetadataBytes),
          );
    _readId3v2Frames(tagBytes, version, flags, totalTagBytes, tags);
  }

  if ((tags.title.isEmpty || tags.artist.isEmpty || tags.album.isEmpty) &&
      fileLength >= 128) {
    final tail = await _readSlice(handle, fileLength - 128, 128);
    if (_startsWithAscii(tail, 0, 'TAG') && tail.length == 128) {
      if (tags.title.isEmpty) tags.title = _decodeLatin1(tail, 3, 30);
      if (tags.artist.isEmpty) tags.setArtist(_decodeLatin1(tail, 33, 30), 1);
      if (tags.album.isEmpty) tags.album = _decodeLatin1(tail, 63, 30);
    }
  }

  if (audioStart < fileLength) {
    tags.duration = await _readMp3Duration(
      handle,
      head,
      audioStart,
      fileLength,
    );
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
  if (version < 2 || version > 4 || (version == 2 && flags & 0x40 != 0)) {
    return;
  }
  // v2.3 sizes describe the de-unsynchronised tag; v2.4 sizes describe
  // individual stored frames, whose payload is de-unsynchronised below.
  if (version < 4 && flags & 0x80 != 0) {
    bytes = _removeUnsync(
      Uint8List.sublistView(
        bytes,
        0,
        tagEnd < bytes.length ? tagEnd : bytes.length,
      ),
    );
    tagEnd = bytes.length;
  }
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
    final frameFlags = isV2 ? 0 : bytes[pos + 9];
    pos += headerSize;
    if (size <= 0 || pos + size > limit) break;

    var payload = Uint8List.sublistView(bytes, pos, pos + size);
    pos += size;
    // Compressed/encrypted frames cannot be interpreted as text.
    if (version == 3 && frameFlags & 0xC0 != 0 ||
        version == 4 && frameFlags & 0x0C != 0) {
      continue;
    }
    if (version == 4 && (frameFlags & 0x02 != 0 || flags & 0x80 != 0)) {
      payload = _removeUnsync(payload);
    }
    var prefix = 0;
    if (version == 3 && frameFlags & 0x20 != 0 ||
        version == 4 && frameFlags & 0x40 != 0) {
      prefix++;
    }
    if (version == 4 && frameFlags & 0x01 != 0) prefix += 4;
    if (prefix >= payload.length) continue;
    payload = Uint8List.sublistView(payload, prefix);

    switch (id) {
      case 'TIT2' || 'TT2':
        final text = _clean(_decodeId3Text(payload));
        if (out.title.isEmpty) out.title = text;
      case 'TPE1' || 'TP1':
        out.setArtist(_decodeId3Text(payload), 4);
      case 'TPE2' || 'TP2':
        out.setAlbumArtist(_decodeId3Text(payload), 2);
      case 'TALB' || 'TAL':
        final text = _clean(_decodeId3Text(payload));
        if (out.album.isEmpty) out.album = text;
      case 'TXXX' || 'TXX':
        final text = _decodeId3Text(payload);
        final separator = text.indexOf('\u0000');
        if (separator > 0) {
          _readNamedTag(
            text.substring(0, separator),
            text.substring(separator + 1),
            out,
          );
        }
    }
  }
}

String _decodeId3Text(Uint8List payload) {
  if (payload.isEmpty) return '';
  final encoding = payload[0];
  final data = payload.sublist(1);
  return switch (encoding) {
    0 => latin1.decode(data),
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
    units.add(code);
  }
  return String.fromCharCodes(units);
}

// Three complete frames establish sync; one isolated marker in tags/payload does
// not. The largest supported Layer III frame is 1441 bytes (including padding).
const _mp3LookaheadBytes = 3 * 1441;
const _mp3StreamMask = 0x001E0C00; // MPEG version, layer and sample rate.

int _mp3Header(Uint8List bytes, int offset) {
  if (offset + 4 > bytes.length || bytes[offset] != 0xFF) return 0;
  final header = _u32BE(bytes, offset);
  if ((header & 0xFFE00000) != 0xFFE00000 ||
      ((header >> 19) & 3) == 1 ||
      ((header >> 17) & 3) != 1 ||
      ((header >> 12) & 15) == 0 ||
      ((header >> 12) & 15) == 15 ||
      ((header >> 10) & 3) == 3 ||
      (header & 3) == 2) {
    return 0;
  }
  return header;
}

int _mp3SampleRate(int header) {
  const rates = [44100, 48000, 32000];
  final version = (header >> 19) & 3;
  return rates[(header >> 10) & 3] >>
      (version == 3
          ? 0
          : version == 2
          ? 1
          : 2);
}

int _mp3FrameLength(int header) {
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
  final isMpeg1 = ((header >> 19) & 3) == 3;
  final bitrate = (isMpeg1 ? mpeg1 : mpeg2)[(header >> 12) & 15];
  return ((isMpeg1 ? 144000 : 72000) * bitrate) ~/ _mp3SampleRate(header) +
      ((header >> 9) & 1);
}

bool _hasMp3FrameChain(
  Uint8List bytes,
  int offset,
  int end,
  int signature,
  bool eof,
) {
  for (var frame = 0; frame < 3; frame++) {
    final header = _mp3Header(bytes, offset);
    if (header == 0 || (header & _mp3StreamMask) != signature) return false;
    offset += _mp3FrameLength(header);
    if (offset > end) return false;
    // Accept a very short, but complete, two-frame file as well.
    if (eof && offset == end && frame == 1) return true;
  }
  return true;
}

final class _Mp3TimingHints {
  const _Mp3TimingHints(this.frames, this.trimSamples);

  final int frames;
  final int trimSamples;
}

_Mp3TimingHints? _readMp3TimingHints(Uint8List bytes, int offset, int header) {
  final end = offset + _mp3FrameLength(header);
  final isMpeg1 = ((header >> 19) & 3) == 3;
  final mono = ((header >> 6) & 3) == 3;
  final sideInfo = isMpeg1 ? (mono ? 17 : 32) : (mono ? 9 : 17);
  final crcBytes = (header & 0x10000) == 0 ? 2 : 0;
  var xing = offset + 4 + crcBytes + sideInfo;
  bool isXing(int at) =>
      at + 12 <= end &&
      (_startsWithAscii(bytes, at, 'Xing') ||
          _startsWithAscii(bytes, at, 'Info'));
  if (!isXing(xing)) {
    // Some encoders keep the conventional Xing offset even with CRC enabled.
    xing -= crcBytes;
    if (!isXing(xing)) return null;
  }
  final flags = _u32BE(bytes, xing + 4);
  if ((flags & 1) == 0 || (flags & ~15) != 0) return null;
  final frames = _u32BE(bytes, xing + 8);
  var encoder = xing + 12;
  if ((flags & 2) != 0) encoder += 4;
  if ((flags & 4) != 0) encoder += 100;
  if ((flags & 8) != 0) encoder += 4;
  var trimSamples = 0;
  if (encoder + 24 <= end &&
      (_startsWithAscii(bytes, encoder, 'LAME') ||
          _startsWithAscii(bytes, encoder, 'Lavc'))) {
    final delay = (bytes[encoder + 21] << 4) | (bytes[encoder + 22] >> 4);
    final padding = ((bytes[encoder + 22] & 15) << 8) | bytes[encoder + 23];
    trimSamples = delay + padding;
  }
  return _Mp3TimingHints(frames, trimSamples);
}

Future<Duration> _readMp3Duration(
  RandomAccessFile handle,
  Uint8List buffer,
  int audioStart,
  int fileLength,
) async {
  // Reuse the initial probe as a rolling buffer. Reads are sequential and
  // bounded, with no allocation, async call or disk seek for individual frames.
  var position = audioStart < buffer.length ? audioStart : 0;
  var end = audioStart < buffer.length ? buffer.length : 0;
  var fileOffset = end == 0 ? audioStart : buffer.length;
  await handle.setPosition(fileOffset);
  var eof = fileOffset >= fileLength;
  var signature = -1;
  var firstHeader = 0;
  var synced = false;
  var frames = 0;
  _Mp3TimingHints? hints;
  while (true) {
    final scanEnd = eof ? end : end - _mp3LookaheadBytes;
    while (position <= scanEnd && position + 4 <= end) {
      final header = _mp3Header(buffer, position);
      final matches =
          header != 0 &&
          (signature < 0 || (header & _mp3StreamMask) == signature);
      final frameLength = matches ? _mp3FrameLength(header) : 0;
      if (!matches || position + frameLength > end) {
        synced = false;
        position++;
        continue;
      }
      if (!synced &&
          !_hasMp3FrameChain(
            buffer,
            position,
            end,
            header & _mp3StreamMask,
            eof,
          )) {
        position++;
        continue;
      }
      if (firstHeader == 0) {
        firstHeader = header;
        signature = header & _mp3StreamMask;
        hints = _readMp3TimingHints(buffer, position, header);
      }
      synced = true;
      frames++;
      position += frameLength;
    }
    if (eof) break;
    final remaining = end - position;
    buffer.setRange(0, remaining, buffer, position);
    final read = await handle.readInto(buffer, remaining);
    fileOffset += read;
    end = remaining + read;
    position = 0;
    eof = read == 0 || fileOffset >= fileLength;
  }
  if (frames == 0) return Duration.zero;
  final samplesPerFrame = ((firstHeader >> 19) & 3) == 3 ? 1152 : 576;
  var samples = frames * samplesPerFrame;
  // Xing's count usually excludes its own non-audio frame. Trust hints only
  // when they agree with the actual complete frames, never extrapolate bytes.
  if (hints != null &&
      hints.frames > 0 &&
      (hints.frames == frames || hints.frames == frames - 1)) {
    samples = hints.frames * samplesPerFrame;
    if (hints.trimSamples < samples) samples -= hints.trimSamples;
  }
  return Duration(
    microseconds:
        samples * Duration.microsecondsPerSecond ~/ _mp3SampleRate(firstHeader),
  );
}

Future<_ParsedTags> _parseFlac(
  RandomAccessFile handle,
  Uint8List head,
  int fileLength,
) async {
  final tags = _ParsedTags();
  if (!_startsWithAscii(head, 0, 'fLaC')) return tags;

  var pos = 4;
  while (pos + 4 <= fileLength) {
    final blockHeader = pos + 4 <= head.length
        ? Uint8List.sublistView(head, pos, pos + 4)
        : await _readSlice(handle, pos, 4);
    if (blockHeader.length < 4) break;
    final isLast = blockHeader[0] & 0x80 != 0;
    final type = blockHeader[0] & 0x7F;
    final length = _u24BE(blockHeader, 1);
    pos += 4;
    if (pos + length > fileLength) break;
    // Skip pictures and padding without loading them just to reach comments.
    if (type != 0 && type != 4 || length > _maxMetadataBytes) {
      pos += length;
      if (isLast) break;
      continue;
    }
    final body = pos + length <= head.length
        ? Uint8List.sublistView(head, pos, pos + length)
        : await _readSlice(handle, pos, length);
    if (body.length < length) break;

    if (type == 0 && length >= 18) {
      final sampleRate = (body[10] << 12) | (body[11] << 4) | (body[12] >> 4);
      final totalSamples = ((body[13] & 0x0F) << 32) | _u32BE(body, 14);
      if (sampleRate > 0 && totalSamples > 0) {
        tags.duration = Duration(
          milliseconds: (totalSamples * 1000) ~/ sampleRate,
        );
      }
    } else if (type == 4) {
      _readVorbisComments(body, 0, tags);
    }
    pos += length;
    if (isLast) break;
  }
  return tags;
}

// An Ogg page holds at most 255 laces of 255 bytes, plus its header.
const _maxOggPageBytes = 27 + 255 + 255 * 255;
const _oggTailBytes = 256 * 1024 + _maxOggPageBytes;

final _oggCrcTable = _createOggCrcTable();

Uint32List _createOggCrcTable() {
  final table = Uint32List(256);
  for (var i = 0; i < table.length; i++) {
    var crc = i << 24;
    for (var bit = 0; bit < 8; bit++) {
      crc =
          ((crc << 1) ^ ((crc & 0x80000000) != 0 ? 0x04C11DB7 : 0)) &
          0xFFFFFFFF;
    }
    table[i] = crc;
  }
  return table;
}

final class _OggPage {
  const _OggPage({
    required this.offset,
    required this.dataStart,
    required this.end,
    required this.serial,
    required this.sequence,
    required this.flags,
    required this.granule,
  });

  final int offset;
  final int dataStart;
  final int end;
  final int serial;
  final int sequence;
  final int flags;
  final int granule;
}

_OggPage? _readOggPage(Uint8List bytes, int offset) {
  if (offset + 27 > bytes.length ||
      !_startsWithAscii(bytes, offset, 'OggS') ||
      bytes[offset + 4] != 0 ||
      (bytes[offset + 5] & ~7) != 0) {
    return null;
  }
  final dataStart = offset + 27 + bytes[offset + 26];
  if (dataStart > bytes.length) return null;
  var end = dataStart;
  for (var i = offset + 27; i < dataStart; i++) {
    end += bytes[i];
  }
  if (end > bytes.length) return null;

  // The tail can begin inside compressed data. A capture pattern alone is not
  // a page boundary; validate its entire lacing table, payload and checksum.
  var crc = 0;
  for (var i = offset; i < end; i++) {
    final value = i >= offset + 22 && i < offset + 26 ? 0 : bytes[i];
    crc =
        ((crc << 8) ^ _oggCrcTable[((crc >> 24) ^ value) & 0xFF]) & 0xFFFFFFFF;
  }
  if (crc != _u32LE(bytes, offset + 22)) return null;
  return _OggPage(
    offset: offset,
    dataStart: dataStart,
    end: end,
    serial: _u32LE(bytes, offset + 14),
    sequence: _u32LE(bytes, offset + 18),
    flags: bytes[offset + 5],
    granule: (_u32LE(bytes, offset + 10) << 32) | _u32LE(bytes, offset + 6),
  );
}

Iterable<_OggPage> _oggPages(Uint8List bytes, {bool search = false}) sync* {
  var offset = 0;
  while (offset + 27 <= bytes.length) {
    final page = _readOggPage(bytes, offset);
    if (page == null) {
      if (!search) break;
      offset++;
      continue;
    }
    yield page;
    offset = page.end;
  }
}

({int serial, int sampleRate, int preSkip})? _findOggStream(Uint8List bytes) {
  for (final page in _oggPages(bytes)) {
    if ((page.flags & 3) != 2 || page.sequence != 0) continue;
    final start = page.dataStart;
    final length = page.end - start;
    if (length >= 19 &&
        _startsWithAscii(bytes, start, 'OpusHead') &&
        bytes[start + 8] < 16 &&
        bytes[start + 9] != 0) {
      return (
        serial: page.serial,
        sampleRate: 48000,
        preSkip: bytes[start + 10] | (bytes[start + 11] << 8),
      );
    }
    if (length >= 30 &&
        bytes[start] == 1 &&
        _startsWithAscii(bytes, start + 1, 'vorbis') &&
        _u32LE(bytes, start + 7) == 0 &&
        bytes[start + 11] != 0 &&
        (bytes[start + 29] & 1) != 0) {
      final sampleRate = _u32LE(bytes, start + 12);
      if (sampleRate > 0) {
        return (serial: page.serial, sampleRate: sampleRate, preSkip: 0);
      }
    }
  }
  return null;
}

Iterable<Uint8List> _oggPackets(Uint8List bytes, int serial) sync* {
  BytesBuilder? pending;
  int? previousSequence;
  for (final page in _oggPages(bytes)) {
    if (page.serial != serial) continue;
    final continued = (page.flags & 1) != 0;
    if (!continued || page.sequence != (previousSequence ?? -1) + 1) {
      pending = null;
    }
    previousSequence = page.sequence;
    var skipPacket = continued && pending == null;
    var start = page.dataStart;
    var end = start;
    for (var i = page.offset + 27; i < page.dataStart; i++) {
      final lace = bytes[i];
      end += lace;
      if (lace == 255) continue;
      if (!skipPacket) {
        final chunk = Uint8List.sublistView(bytes, start, end);
        if (pending != null) {
          pending.add(chunk);
          yield pending.takeBytes();
          pending = null;
        } else {
          yield chunk;
        }
      }
      skipPacket = false;
      start = end;
    }
    if (!skipPacket && start < end) {
      (pending ??= BytesBuilder(
        copy: false,
      )).add(Uint8List.sublistView(bytes, start, end));
    }
  }
}

Future<_ParsedTags> _parseOgg(
  RandomAccessFile handle,
  Uint8List head,
  int fileLength,
) async {
  final tags = _ParsedTags();
  final stream = _findOggStream(head);
  if (stream == null) return tags;
  var commentsRead = false;
  for (var attempt = 0; attempt < 2; attempt++) {
    final bytes = attempt == 0
        ? head
        : await _readSlice(handle, 0, _maxMetadataBytes);
    for (final packet in _oggPackets(bytes, stream.serial)) {
      final comments = _oggComments(packet);
      if (comments == null) continue;
      _readVorbisComments(comments, 0, tags);
      commentsRead = true;
      break;
    }
    if (commentsRead || head.length >= fileLength) break;
  }

  final tail = fileLength <= head.length
      ? head
      : await _readSlice(
          handle,
          fileLength > _oggTailBytes ? fileLength - _oggTailBytes : 0,
          _oggTailBytes,
        );
  var lastSequence = -1;
  var lastGranule = -1;
  for (final page in _oggPages(tail, search: true)) {
    if (page.serial != stream.serial || page.sequence <= lastSequence) continue;
    lastSequence = page.sequence;
    // -1 denotes a page with no completed packet; a truncated final page is
    // ignored by the page reader, leaving the last complete page's duration.
    if (page.granule < lastGranule) continue;
    lastGranule = page.granule;
  }
  final samples = lastGranule - stream.preSkip;
  if (samples > 0) {
    // Opus granules always use 48 kHz, not OpusHead's input-rate hint.
    tags.duration = Duration(
      microseconds:
          samples * Duration.microsecondsPerSecond ~/ stream.sampleRate,
    );
  }
  return tags;
}

Uint8List? _oggComments(Uint8List packet) {
  if (packet.length >= 8 && _startsWithAscii(packet, 0, 'OpusTags')) {
    return Uint8List.sublistView(packet, 8);
  }
  if (packet.length >= 7 &&
      packet[0] == 3 &&
      _startsWithAscii(packet, 1, 'vorbis')) {
    return Uint8List.sublistView(packet, 7);
  }
  return null;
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
    _readNamedTag(comment.substring(0, eq), comment.substring(eq + 1), out);
  }
}

Future<_ParsedTags> _parseWav(
  RandomAccessFile handle,
  Uint8List head,
  int fileLength,
) async {
  final tags = _ParsedTags();
  if (!_startsWithAscii(head, 0, 'RIFF') ||
      !_startsWithAscii(head, 8, 'WAVE')) {
    return tags;
  }
  var byteRate = 0;
  var dataSize = 0;
  var pos = 12;
  while (pos + 8 <= fileLength) {
    final header = await _readSlice(handle, pos, 8);
    if (header.length < 8) break;
    final id = String.fromCharCodes(header, 0, 4);
    final size = _u32LE(header, 4);
    pos += 8;
    if (id == 'data') dataSize = size;
    if (id == 'fmt ' && size >= 16) {
      final fmt = await _readSlice(handle, pos, 16);
      if (fmt.length == 16) byteRate = _u32LE(fmt, 8);
    } else if (size <= _maxMetadataBytes && pos + size <= fileLength) {
      if (id == 'LIST') {
        final info = await _readSlice(handle, pos, size);
        if (_startsWithAscii(info, 0, 'INFO')) {
          var entry = 4;
          while (entry + 8 <= info.length) {
            final key = String.fromCharCodes(info, entry, entry + 4);
            final length = _u32LE(info, entry + 4);
            entry += 8;
            if (entry + length > info.length) break;
            final raw = Uint8List.sublistView(info, entry, entry + length);
            // INFO is historically Latin-1; modern encoders also emit UTF-8.
            String text;
            try {
              text = utf8.decode(raw);
            } on FormatException {
              text = latin1.decode(raw);
            }
            switch (key) {
              case 'INAM':
                _readNamedTag('TITLE', text, tags);
              case 'IART':
                _readNamedTag('ARTIST', text, tags);
              case 'IPRD':
                _readNamedTag('ALBUM', text, tags);
            }
            entry += length + (length.isOdd ? 1 : 0);
          }
        }
      } else if (id.toLowerCase() == 'id3 ') {
        final id3 = await _readSlice(handle, pos, size);
        if (id3.length >= 10 && _startsWithAscii(id3, 0, 'ID3')) {
          _readId3v2Frames(
            id3,
            id3[3],
            id3[5],
            10 + _synchsafe32(id3, 6),
            tags,
          );
        }
      }
    }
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

    if (type == 'moov' && size <= _maxMetadataBytes) {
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

void _walkMp4Boxes(
  Uint8List bytes,
  int start,
  int end,
  _ParsedTags out, {
  List<String> keys = const [],
}) {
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
        _walkMp4Boxes(bytes, bodyStart, bodyEnd, out, keys: keys);
      case 'meta':
        if (bodyStart + 4 <= bodyEnd) {
          _walkMp4Boxes(
            bytes,
            bodyStart + 4,
            bodyEnd,
            out,
            keys: _readMp4Keys(bytes, bodyStart + 4, bodyEnd),
          );
        }
      case '\u00A9nam' || '\u00A9ART' || '\u00A9alb' || 'aART' || '\u00A9aut':
        final text = _readMp4DataText(bytes, bodyStart, bodyEnd);
        switch (type) {
          case '\u00A9nam':
            _readNamedTag('TITLE', text, out);
          case '\u00A9ART':
            _readNamedTag('ARTIST', text, out);
          case 'aART':
            _readNamedTag('ALBUMARTIST', text, out);
          case '\u00A9aut':
            _readNamedTag('AUTHOR', text, out);
          case '\u00A9alb':
            _readNamedTag('ALBUM', text, out);
        }
      case '----':
        var entry = bodyStart;
        var name = '';
        var mean = '';
        while (entry + 12 <= bodyEnd) {
          final length = _u32BE(bytes, entry);
          if (length < 12 || entry + length > bodyEnd) break;
          final key = String.fromCharCodes(bytes, entry + 4, entry + 8);
          if (key == 'name' || key == 'mean') {
            final text = utf8.decode(
              Uint8List.sublistView(bytes, entry + 12, entry + length),
              allowMalformed: true,
            );
            if (key == 'name') name = text;
            if (key == 'mean') mean = text;
          }
          entry += length;
        }
        if (mean == 'com.apple.iTunes') {
          _readNamedTag(name, _readMp4DataText(bytes, bodyStart, bodyEnd), out);
        }
      default:
        final index = _u32BE(bytes, pos + 4);
        if (index > 0 && index <= keys.length) {
          final key = keys[index - 1];
          const prefix = 'com.apple.quicktime.';
          if (key.startsWith(prefix)) {
            _readNamedTag(
              key.substring(prefix.length),
              _readMp4DataText(bytes, bodyStart, bodyEnd),
              out,
            );
          }
        }
    }
    pos = bodyEnd;
  }
}

List<String> _readMp4Keys(Uint8List bytes, int start, int end) {
  var pos = start;
  while (pos + 8 <= end) {
    final size = _u32BE(bytes, pos);
    if (size < 8 || pos + size > end) break;
    if (_startsWithAscii(bytes, pos + 4, 'keys') && size >= 16) {
      final keys = <String>[];
      final count = _u32BE(bytes, pos + 12);
      var entry = pos + 16;
      for (var i = 0; i < count && entry + 8 <= pos + size; i++) {
        final length = _u32BE(bytes, entry);
        if (length < 8 || entry + length > pos + size) break;
        keys.add(
          _startsWithAscii(bytes, entry + 4, 'mdta')
              ? utf8.decode(
                  Uint8List.sublistView(bytes, entry + 8, entry + length),
                  allowMalformed: true,
                )
              : '',
        );
        entry += length;
      }
      return keys;
    }
    pos += size;
  }
  return const [];
}

String _readMp4DataText(Uint8List bytes, int start, int end) {
  var pos = start;
  while (pos + 8 <= end) {
    final size = _u32BE(bytes, pos);
    final type = String.fromCharCodes(bytes, pos + 4, pos + 8);
    if (size < 8 || pos + size > end) break;
    if (type == 'data' && pos + 16 <= pos + size) {
      final data = Uint8List.sublistView(bytes, pos + 16, pos + size);
      final encoding = _u32BE(bytes, pos + 8) & 0xFFFFFF;
      return _clean(
        encoding == 2
            ? _decodeUtf16(data, bigEndian: true)
            : utf8.decode(data, allowMalformed: true),
      );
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
  final stream = _findOggStream(bytes);
  if (stream == null) return null;
  for (final packet in _oggPackets(bytes, stream.serial)) {
    final comments = _oggComments(packet);
    if (comments != null) return _findOggPictureComment(comments);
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
