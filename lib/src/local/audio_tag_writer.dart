import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

const _maxTagRewriteBytes = 24 * 1024 * 1024;
const _copyChunkBytes = 64 * 1024;

/// Writes a copy of [sourcePath] to [targetPath] with updated metadata tags and
/// cover artwork embedded directly in the container, without modifying the
/// original file.
///
/// Returns `true` when [sourcePath] uses a writable container (MP3, FLAC,
/// Ogg Vorbis/Opus, or MP4/M4A) and the tagged file was written to
/// [targetPath]. Returns `false` if the container is unsupported or malformed,
/// leaving [targetPath] untouched.
Future<bool> writeAudioTagsToFile(
  String sourcePath,
  String targetPath, {
  String? title,
  String? artist,
  String? album,
  Uint8List? artworkBytes,
  bool stripArtwork = false,
}) async {
  if (title == null &&
      artist == null &&
      album == null &&
      artworkBytes == null &&
      !stripArtwork) {
    return false;
  }
  final source = File(sourcePath);
  RandomAccessFile? handle;
  try {
    final fileLength = await source.length();
    if (fileLength < 12) return false;
    handle = await source.open();
    final head = await _readRange(handle, 0, math.min(64, fileLength));
    final format = _detectWritableFormat(head, sourcePath);
    if (format == null) return false;

    final tempTarget = File(
      '$targetPath.tagging.${pid}_${DateTime.now().microsecondsSinceEpoch}',
    );
    var written = false;
    try {
      written = switch (format) {
        _WritableFormat.mp3 => await _writeMp3(
          handle,
          fileLength,
          tempTarget,
          title: title,
          artist: artist,
          album: album,
          artworkBytes: artworkBytes,
          stripArtwork: stripArtwork,
        ),
        _WritableFormat.flac => await _writeFlac(
          handle,
          fileLength,
          tempTarget,
          title: title,
          artist: artist,
          album: album,
          artworkBytes: artworkBytes,
          stripArtwork: stripArtwork,
        ),
        _WritableFormat.ogg => await _writeOgg(
          handle,
          fileLength,
          tempTarget,
          title: title,
          artist: artist,
          album: album,
          artworkBytes: artworkBytes,
          stripArtwork: stripArtwork,
        ),
        _WritableFormat.mp4 => await _writeMp4(
          handle,
          fileLength,
          tempTarget,
          title: title,
          artist: artist,
          album: album,
          artworkBytes: artworkBytes,
          stripArtwork: stripArtwork,
        ),
      };
      if (!written) return false;
      final outFile = File(targetPath);
      await outFile.parent.create(recursive: true);
      if (await outFile.exists()) {
        await outFile.delete();
      }
      await tempTarget.rename(targetPath);
      return true;
    } finally {
      if (!written && await tempTarget.exists()) {
        try {
          await tempTarget.delete();
        } on FileSystemException {
          // Ignore temp cleanup failure.
        }
      }
    }
  } on FileSystemException {
    return false;
  } finally {
    await handle?.close();
  }
}

/// Stages a temporary tagged copy of [sourcePath] in the system temp directory
/// and returns its path, or `null` if [sourcePath] could not be tagged.
Future<String?> stageTaggedAudioCopy(
  String sourcePath, {
  String? title,
  String? artist,
  String? album,
  Uint8List? artworkBytes,
  bool stripArtwork = false,
}) async {
  final dot = sourcePath.lastIndexOf('.');
  final slash = math.max(
    sourcePath.lastIndexOf('/'),
    sourcePath.lastIndexOf('\\'),
  );
  final ext = dot > slash ? sourcePath.substring(dot) : '';
  final tempPath =
      '${Directory.systemTemp.path}${Platform.pathSeparator}'
      'sone_tagged_${pid}_${DateTime.now().microsecondsSinceEpoch}$ext';
  final ok = await writeAudioTagsToFile(
    sourcePath,
    tempPath,
    title: title,
    artist: artist,
    album: album,
    artworkBytes: artworkBytes,
    stripArtwork: stripArtwork,
  );
  return ok ? tempPath : null;
}

Future<void> deleteTempTaggedFile(String path) async {
  try {
    final file = File(path);
    if (await file.exists()) await file.delete();
  } on FileSystemException {
    // Ignore temporary share cleanup failure.
  }
}

enum _WritableFormat { mp3, flac, ogg, mp4 }

_WritableFormat? _detectWritableFormat(Uint8List head, String path) {
  if (_startsWithAscii(head, 0, 'fLaC')) return _WritableFormat.flac;
  if (_startsWithAscii(head, 0, 'OggS')) return _WritableFormat.ogg;
  if (head.length >= 8 && _startsWithAscii(head, 4, 'ftyp')) {
    return _WritableFormat.mp4;
  }
  if (_startsWithAscii(head, 0, 'ID3')) return _WritableFormat.mp3;
  if (head.length >= 2 && head[0] == 0xFF && (head[1] & 0xE0) == 0xE0) {
    return _WritableFormat.mp3;
  }
  final lower = path.toLowerCase();
  if (lower.endsWith('.mp3')) return _WritableFormat.mp3;
  if (lower.endsWith('.flac')) return _WritableFormat.flac;
  if (lower.endsWith('.ogg') || lower.endsWith('.opus')) {
    return _WritableFormat.ogg;
  }
  if (lower.endsWith('.m4a') || lower.endsWith('.mp4')) {
    return _WritableFormat.mp4;
  }
  return null;
}

// ---------------------------------------------------------------------------
// MP3 (ID3v2.3)
// ---------------------------------------------------------------------------

Future<bool> _writeMp3(
  RandomAccessFile source,
  int fileLength,
  File target, {
  String? title,
  String? artist,
  String? album,
  Uint8List? artworkBytes,
  required bool stripArtwork,
}) async {
  final head = await _readRange(source, 0, math.min(10, fileLength));
  var audioStart = 0;
  final preservedFrames = <({String id, Uint8List body})>[];

  if (head.length == 10 && _startsWithAscii(head, 0, 'ID3')) {
    final version = head[3];
    final tagFlags = head[5];
    final tagSize = _synchsafe32(head, 6);
    final totalTag = 10 + tagSize;
    if (totalTag <= fileLength && totalTag <= _maxTagRewriteBytes) {
      audioStart = totalTag;
      if ((version == 3 || version == 4) && (tagFlags & 0x80) == 0) {
        final rawTag = await _readRange(source, 0, totalTag);
        var pos = 10;
        if ((tagFlags & 0x40) != 0 && pos + 4 <= rawTag.length) {
          final extSize = version == 4
              ? _synchsafe32(rawTag, pos)
              : _u32BE(rawTag, pos);
          pos += version == 4 ? extSize : 4 + extSize;
        }
        while (pos + 10 <= rawTag.length) {
          if (rawTag[pos] == 0) break;
          final id = String.fromCharCodes(rawTag, pos, pos + 4);
          final size = version == 4
              ? _synchsafe32(rawTag, pos + 4)
              : _u32BE(rawTag, pos + 4);
          final flag1 = rawTag[pos + 8];
          final flag2 = rawTag[pos + 9];
          pos += 10;
          if (size <= 0 || pos + size > rawTag.length) break;
          final body = Uint8List.sublistView(rawTag, pos, pos + size);
          pos += size;

          if (!_isValidId3FrameId(id)) break;
          final skipReplaced =
              (title != null && id == 'TIT2') ||
              (artist != null && id == 'TPE1') ||
              (album != null && id == 'TALB') ||
              ((artworkBytes != null || stripArtwork) && id == 'APIC');
          if (skipReplaced) continue;
          // Preserve uncompressed/unencrypted frames; skip v2.4-specific flags.
          if ((flag1 & 0x1F) != 0 || (flag2 & 0xCF) != 0) continue;
          if (version == 4 && (flag2 & 0x03) != 0) continue;
          preservedFrames.add((id: id, body: Uint8List.fromList(body)));
        }
      }
    }
  }

  final frames = BytesBuilder(copy: false);
  for (final frame in preservedFrames) {
    _appendId3v23Frame(frames, frame.id, frame.body);
  }
  if (title != null) {
    _appendId3v23Frame(frames, 'TIT2', _encodeId3Utf16Le(title));
  }
  if (artist != null) {
    _appendId3v23Frame(frames, 'TPE1', _encodeId3Utf16Le(artist));
  }
  if (album != null) {
    _appendId3v23Frame(frames, 'TALB', _encodeId3Utf16Le(album));
  }
  if (artworkBytes != null && !stripArtwork) {
    final mime = _detectImageMime(artworkBytes);
    if (mime != null) {
      final apic = BytesBuilder(copy: false)
        ..addByte(0x00) // ISO-8859-1
        ..add(latin1.encode(mime))
        ..addByte(0x00)
        ..addByte(0x03) // Front Cover
        ..addByte(0x00) // Empty description
        ..add(artworkBytes);
      _appendId3v23Frame(frames, 'APIC', apic.takeBytes());
    }
  }

  final frameBytes = frames.takeBytes();
  final header = Uint8List(10)
    ..[0] = 0x49
    ..[1] = 0x44
    ..[2] = 0x33
    ..[3] = 0x03
    ..[4] = 0x00
    ..[5] = 0x00;
  _writeSynchsafe32(header, 6, frameBytes.length);

  final out = target.openWrite();
  try {
    out.add(header);
    out.add(frameBytes);
    await _copyRange(source, out, audioStart, fileLength - audioStart);
    await out.flush();
  } finally {
    await out.close();
  }
  return true;
}

bool _isValidId3FrameId(String id) {
  if (id.length != 4) return false;
  for (var i = 0; i < 4; i++) {
    final c = id.codeUnitAt(i);
    final isUpper = c >= 0x41 && c <= 0x5A;
    final isDigit = c >= 0x30 && c <= 0x39;
    if (!isUpper && !isDigit) return false;
  }
  return true;
}

void _appendId3v23Frame(BytesBuilder out, String id, Uint8List body) {
  final header = Uint8List(10);
  for (var i = 0; i < 4; i++) {
    header[i] = id.codeUnitAt(i);
  }
  _writeU32BE(header, 4, body.length);
  out.add(header);
  out.add(body);
}

Uint8List _encodeId3Utf16Le(String text) {
  final units = text.codeUnits;
  final out = Uint8List(3 + units.length * 2)
    ..[0] =
        0x01 // UTF-16 with BOM
    ..[1] = 0xFF
    ..[2] = 0xFE;
  for (var i = 0; i < units.length; i++) {
    out[3 + i * 2] = units[i] & 0xFF;
    out[4 + i * 2] = (units[i] >> 8) & 0xFF;
  }
  return out;
}

// ---------------------------------------------------------------------------
// FLAC
// ---------------------------------------------------------------------------

Future<bool> _writeFlac(
  RandomAccessFile source,
  int fileLength,
  File target, {
  String? title,
  String? artist,
  String? album,
  Uint8List? artworkBytes,
  required bool stripArtwork,
}) async {
  final magic = await _readRange(source, 0, math.min(4, fileLength));
  if (!_startsWithAscii(magic, 0, 'fLaC')) return false;

  var pos = 4;
  Uint8List? streamInfo;
  final otherBlocks = <({int type, Uint8List body})>[];
  String vendor = 'Sone';
  final comments = <String>[];

  while (pos + 4 <= fileLength) {
    final hdr = await _readRange(source, pos, 4);
    if (hdr.length < 4) return false;
    final isLast = (hdr[0] & 0x80) != 0;
    final type = hdr[0] & 0x7F;
    final length = _u24BE(hdr, 1);
    pos += 4;
    if (pos + length > fileLength || length > _maxTagRewriteBytes) {
      return false;
    }

    if (type == 0) {
      streamInfo = await _readRange(source, pos, length);
    } else if (type == 4) {
      final body = await _readRange(source, pos, length);
      final parsed = _decodeVorbisComments(body);
      if (parsed != null) {
        vendor = parsed.vendor;
        comments.addAll(parsed.comments);
      }
    } else if (type == 1) {
      // Drop old padding; metadata blocks are rebuilt compactly.
    } else if (type == 6 && (artworkBytes != null || stripArtwork)) {
      // Replaced or stripped below.
    } else {
      otherBlocks.add((
        type: type,
        body: await _readRange(source, pos, length),
      ));
    }
    pos += length;
    if (isLast) break;
  }
  if (streamInfo == null) return false;
  final audioStart = pos;

  final updatedComments = _mergeVorbisComments(
    comments,
    title: title,
    artist: artist,
    album: album,
  );
  final vorbisBlock = _encodeVorbisComments(vendor, updatedComments);

  final blocks = <({int type, Uint8List body})>[
    (type: 0, body: streamInfo),
    ...otherBlocks,
    (type: 4, body: vorbisBlock),
  ];
  if (artworkBytes != null && !stripArtwork) {
    final picBlock = _encodeFlacPicture(artworkBytes);
    if (picBlock != null) {
      blocks.add((type: 6, body: picBlock));
    }
  }

  final out = target.openWrite();
  try {
    out.add(ascii.encode('fLaC'));
    for (var i = 0; i < blocks.length; i++) {
      final block = blocks[i];
      final isLast = i == blocks.length - 1;
      final hdr = Uint8List(4)
        ..[0] = (isLast ? 0x80 : 0x00) | (block.type & 0x7F);
      _writeU24BE(hdr, 1, block.body.length);
      out.add(hdr);
      out.add(block.body);
    }
    await _copyRange(source, out, audioStart, fileLength - audioStart);
    await out.flush();
  } finally {
    await out.close();
  }
  return true;
}

// ---------------------------------------------------------------------------
// Ogg (Vorbis / Opus)
// ---------------------------------------------------------------------------

Future<bool> _writeOgg(
  RandomAccessFile source,
  int fileLength,
  File target, {
  String? title,
  String? artist,
  String? album,
  Uint8List? artworkBytes,
  required bool stripArtwork,
}) async {
  final probeLen = math.min(fileLength, _maxTagRewriteBytes);
  final probe = await _readRange(source, 0, probeLen);
  final pages = _parseOggPages(probe);
  if (pages.length < 2) return false;

  final serial = pages.first.serial;
  // Walk packets of the primary logical stream to locate packet 1 (comment header).
  var packetIndex = 0;
  var packetBuf = BytesBuilder(copy: false);
  var commentStartPage = -1;
  var commentEndPage = -1;
  Uint8List? commentPacket;
  final trailingPackets = <Uint8List>[];
  var commentEndGranule = 0;

  for (var pageIdx = 0; pageIdx < pages.length; pageIdx++) {
    final page = pages[pageIdx];
    if (page.serial != serial) continue;

    var payloadCursor = page.dataStart;
    final segCount = page.segments.length;
    var segIdx = 0;
    while (segIdx < segCount) {
      if (packetIndex == 1 && commentStartPage == -1) {
        commentStartPage = pageIdx;
      }
      final segLen = page.segments[segIdx];
      packetBuf.add(
        Uint8List.sublistView(probe, payloadCursor, payloadCursor + segLen),
      );
      payloadCursor += segLen;
      segIdx++;
      if (segLen < 255) {
        final completed = packetBuf.takeBytes();
        if (packetIndex == 1) {
          commentPacket = completed;
          commentEndPage = pageIdx;
          commentEndGranule = page.granule;
          // Any remaining segments on this same page (e.g. Vorbis setup packet)
          // must be preserved on a following page before audio pages begin.
          while (segIdx < segCount) {
            final extraBuf = BytesBuilder(copy: false);
            var closedExtra = false;
            while (segIdx < segCount) {
              final extraLen = page.segments[segIdx];
              extraBuf.add(
                Uint8List.sublistView(
                  probe,
                  payloadCursor,
                  payloadCursor + extraLen,
                ),
              );
              payloadCursor += extraLen;
              segIdx++;
              if (extraLen < 255) {
                trailingPackets.add(extraBuf.takeBytes());
                closedExtra = true;
                break;
              }
            }
            if (!closedExtra) {
              // Packet spans into the next page; pull the rest of it.
              return false;
            }
          }
          break;
        }
        packetIndex++;
      }
    }
    if (commentPacket != null) break;
  }

  if (commentPacket == null || commentStartPage < 0 || commentEndPage < 0) {
    return false;
  }

  final String prefix;
  final Uint8List commentPayload;
  if (commentPacket.length >= 8 &&
      _startsWithAscii(commentPacket, 0, 'OpusTags')) {
    prefix = 'OpusTags';
    commentPayload = Uint8List.sublistView(commentPacket, 8);
  } else if (commentPacket.length >= 7 &&
      commentPacket[0] == 3 &&
      _startsWithAscii(commentPacket, 1, 'vorbis')) {
    prefix = '\x03vorbis';
    commentPayload = Uint8List.sublistView(commentPacket, 7);
  } else {
    return false;
  }

  final decoded = _decodeVorbisComments(commentPayload);
  if (decoded == null) return false;

  final updatedComments = _mergeVorbisComments(
    decoded.comments,
    title: title,
    artist: artist,
    album: album,
    stripPictures: artworkBytes != null || stripArtwork,
  );
  if (artworkBytes != null && !stripArtwork) {
    final pic = _encodeFlacPicture(artworkBytes);
    if (pic != null) {
      updatedComments.add('METADATA_BLOCK_PICTURE=${base64Encode(pic)}');
    }
  }
  final newCommentBody = _encodeVorbisComments(decoded.vendor, updatedComments);
  final newPacket = Uint8List(prefix.length + newCommentBody.length);
  for (var i = 0; i < prefix.length; i++) {
    newPacket[i] = prefix.codeUnitAt(i);
  }
  newPacket.setRange(prefix.length, newPacket.length, newCommentBody);

  final startOffset = pages[commentStartPage].offset;
  final restOffset = pages[commentEndPage].end;
  final firstSeq = pages[commentStartPage].sequence;
  final oldPageCount = commentEndPage - commentStartPage + 1;

  var nextSeq = firstSeq;
  final rebuiltPages = BytesBuilder(copy: false);
  void emitPacketPages(Uint8List packet, int endGranule) {
    final chunks = _segmentOggPacket(packet);
    var offset = 0;
    for (var i = 0; i < chunks.length; i++) {
      final segs = chunks[i];
      final dataLen = segs.fold<int>(0, (sum, s) => sum + s);
      final pageData = Uint8List.sublistView(packet, offset, offset + dataLen);
      offset += dataLen;
      final isCont = i > 0;
      final isLastOfPacket = i == chunks.length - 1;
      rebuiltPages.add(
        _buildOggPage(
          headerType: isCont ? 0x01 : 0x00,
          granule: isLastOfPacket ? endGranule : -1,
          serial: serial,
          sequence: nextSeq++,
          segments: segs,
          payload: pageData,
        ),
      );
    }
  }

  emitPacketPages(newPacket, trailingPackets.isEmpty ? commentEndGranule : 0);
  for (var i = 0; i < trailingPackets.length; i++) {
    emitPacketPages(
      trailingPackets[i],
      i == trailingPackets.length - 1 ? commentEndGranule : 0,
    );
  }

  final newPageCount = nextSeq - firstSeq;
  final seqDelta = newPageCount - oldPageCount;

  final out = target.openWrite();
  try {
    await _copyRange(source, out, 0, startOffset);
    out.add(rebuiltPages.takeBytes());
    if (seqDelta == 0) {
      await _copyRange(source, out, restOffset, fileLength - restOffset);
    } else {
      await _copyOggPagesWithSeqDelta(
        source,
        out,
        restOffset,
        fileLength,
        serial,
        seqDelta,
      );
    }
    await out.flush();
  } finally {
    await out.close();
  }
  return true;
}

Future<void> _copyOggPagesWithSeqDelta(
  RandomAccessFile source,
  IOSink out,
  int startOffset,
  int fileLength,
  int targetSerial,
  int seqDelta,
) async {
  var pos = startOffset;
  while (pos + 27 <= fileLength) {
    final hdr = await _readRange(source, pos, 27);
    if (hdr.length < 27 || !_startsWithAscii(hdr, 0, 'OggS')) break;
    final segCount = hdr[26];
    if (pos + 27 + segCount > fileLength) break;
    final segTable = await _readRange(source, pos + 27, segCount);
    if (segTable.length < segCount) break;
    var payloadLen = 0;
    for (final len in segTable) {
      payloadLen += len;
    }
    if (pos + 27 + segCount + payloadLen > fileLength) break;
    final payload = await _readRange(source, pos + 27 + segCount, payloadLen);
    if (payload.length < payloadLen) break;

    final pageSerial = _u32LE(hdr, 14);
    final updatedHeader = Uint8List.fromList(hdr);
    if (pageSerial == targetSerial) {
      final seq = _u32LE(updatedHeader, 18) + seqDelta;
      _writeU32LE(updatedHeader, 18, seq);
      // Recompute Ogg CRC with CRC field (bytes 22..25) zeroed.
      updatedHeader[22] = 0;
      updatedHeader[23] = 0;
      updatedHeader[24] = 0;
      updatedHeader[25] = 0;
      var crc = _oggCrcUpdate(0, updatedHeader);
      crc = _oggCrcUpdate(crc, segTable);
      crc = _oggCrcUpdate(crc, payload);
      _writeU32LE(updatedHeader, 22, crc);
    }
    out.add(updatedHeader);
    out.add(segTable);
    out.add(payload);
    pos += 27 + segCount + payloadLen;
  }
  if (pos < fileLength) {
    await _copyRange(source, out, pos, fileLength - pos);
  }
}

final class _RawOggPage {
  const _RawOggPage({
    required this.offset,
    required this.dataStart,
    required this.end,
    required this.serial,
    required this.sequence,
    required this.granule,
    required this.segments,
  });

  final int offset;
  final int dataStart;
  final int end;
  final int serial;
  final int sequence;
  final int granule;
  final List<int> segments;
}

List<_RawOggPage> _parseOggPages(Uint8List bytes) {
  final pages = <_RawOggPage>[];
  var pos = 0;
  while (pos + 27 <= bytes.length) {
    if (!_startsWithAscii(bytes, pos, 'OggS')) break;
    final segCount = bytes[pos + 26];
    final dataStart = pos + 27 + segCount;
    if (dataStart > bytes.length) break;
    var payloadLen = 0;
    final segments = List<int>.filled(segCount, 0);
    for (var i = 0; i < segCount; i++) {
      final len = bytes[pos + 27 + i];
      segments[i] = len;
      payloadLen += len;
    }
    final end = dataStart + payloadLen;
    if (end > bytes.length) break;
    pages.add(
      _RawOggPage(
        offset: pos,
        dataStart: dataStart,
        end: end,
        serial: _u32LE(bytes, pos + 14),
        sequence: _u32LE(bytes, pos + 18),
        granule: _i64LE(bytes, pos + 6),
        segments: segments,
      ),
    );
    pos = end;
  }
  return pages;
}

List<List<int>> _segmentOggPacket(Uint8List packet) {
  // Split into pages of at most 255 segments (max ~65KB per page).
  final allSegs = <int>[];
  var remaining = packet.length;
  while (remaining >= 255) {
    allSegs.add(255);
    remaining -= 255;
  }
  allSegs.add(remaining);

  final pages = <List<int>>[];
  for (var i = 0; i < allSegs.length; i += 255) {
    pages.add(allSegs.sublist(i, math.min(i + 255, allSegs.length)));
  }
  return pages;
}

Uint8List _buildOggPage({
  required int headerType,
  required int granule,
  required int serial,
  required int sequence,
  required List<int> segments,
  required Uint8List payload,
}) {
  final hdr = Uint8List(27 + segments.length)
    ..[0] = 0x4F
    ..[1] = 0x67
    ..[2] = 0x67
    ..[3] = 0x53
    ..[4] =
        0x00 // stream_structure_version
    ..[5] = headerType;
  _writeI64LE(hdr, 6, granule);
  _writeU32LE(hdr, 14, serial);
  _writeU32LE(hdr, 18, sequence);
  hdr[26] = segments.length;
  for (var i = 0; i < segments.length; i++) {
    hdr[27 + i] = segments[i];
  }
  var crc = _oggCrcUpdate(0, hdr);
  crc = _oggCrcUpdate(crc, payload);
  _writeU32LE(hdr, 22, crc);

  final out = Uint8List(hdr.length + payload.length);
  out.setRange(0, hdr.length, hdr);
  out.setRange(hdr.length, out.length, payload);
  return out;
}

final _oggCrcTable = _buildOggCrcTable();

Uint32List _buildOggCrcTable() {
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
}

int _oggCrcUpdate(int initial, Uint8List data) {
  var crc = initial;
  for (final b in data) {
    crc = ((crc << 8) ^ _oggCrcTable[((crc >> 24) ^ b) & 0xFF]) & 0xFFFFFFFF;
  }
  return crc;
}

// ---------------------------------------------------------------------------
// Vorbis Comments + FLAC Picture helpers
// ---------------------------------------------------------------------------

({String vendor, List<String> comments})? _decodeVorbisComments(
  Uint8List data,
) {
  if (data.length < 8) return null;
  final vendorLen = _u32LE(data, 0);
  var pos = 4 + vendorLen;
  if (vendorLen < 0 || pos + 4 > data.length) return null;
  final vendor = utf8.decode(
    Uint8List.sublistView(data, 4, pos),
    allowMalformed: true,
  );
  final count = _u32LE(data, pos);
  pos += 4;
  final comments = <String>[];
  for (var i = 0; i < count && pos + 4 <= data.length; i++) {
    final len = _u32LE(data, pos);
    pos += 4;
    if (len < 0 || pos + len > data.length) return null;
    comments.add(
      utf8.decode(
        Uint8List.sublistView(data, pos, pos + len),
        allowMalformed: true,
      ),
    );
    pos += len;
  }
  return (vendor: vendor, comments: comments);
}

List<String> _mergeVorbisComments(
  List<String> existing, {
  String? title,
  String? artist,
  String? album,
  bool stripPictures = false,
}) {
  final out = <String>[];
  for (final entry in existing) {
    final eq = entry.indexOf('=');
    final key = eq > 0 ? entry.substring(0, eq).toUpperCase() : '';
    if ((title != null && key == 'TITLE') ||
        (artist != null && (key == 'ARTIST' || key == 'ARTISTS')) ||
        (album != null && key == 'ALBUM') ||
        (stripPictures && key == 'METADATA_BLOCK_PICTURE')) {
      continue;
    }
    out.add(entry);
  }
  if (title != null) out.add('TITLE=$title');
  if (artist != null) out.add('ARTIST=$artist');
  if (album != null) out.add('ALBUM=$album');
  return out;
}

Uint8List _encodeVorbisComments(String vendor, List<String> comments) {
  final vendorBytes = utf8.encode(vendor);
  final encodedComments = [for (final c in comments) utf8.encode(c)];
  final builder = BytesBuilder();
  final lenBuf = Uint8List(4);
  _writeU32LE(lenBuf, 0, vendorBytes.length);
  builder.add(lenBuf);
  builder.add(vendorBytes);
  _writeU32LE(lenBuf, 0, encodedComments.length);
  builder.add(lenBuf);
  for (final item in encodedComments) {
    _writeU32LE(lenBuf, 0, item.length);
    builder.add(lenBuf);
    builder.add(item);
  }
  return builder.takeBytes();
}

Uint8List? _encodeFlacPicture(Uint8List image) {
  final mime = _detectImageMime(image);
  if (mime == null) return null;
  final mimeBytes = ascii.encode(mime);
  final out = Uint8List(32 + mimeBytes.length + image.length);
  _writeU32BE(out, 0, 3); // Front Cover
  _writeU32BE(out, 4, mimeBytes.length);
  out.setRange(8, 8 + mimeBytes.length, mimeBytes);
  var pos = 8 + mimeBytes.length;
  _writeU32BE(out, pos, 0); // Description length = 0
  pos += 4;
  // Width, height, depth, color count = 0 (16 zero bytes already initialized)
  pos += 16;
  _writeU32BE(out, pos, image.length);
  pos += 4;
  out.setRange(pos, pos + image.length, image);
  return out;
}

// ---------------------------------------------------------------------------
// MP4 / M4A
// ---------------------------------------------------------------------------

final class _Mp4BoxRef {
  const _Mp4BoxRef({
    required this.type,
    required this.offset,
    required this.size,
    required this.headerLen,
  });

  final String type;
  final int offset;
  final int size;
  final int headerLen;
}

Future<bool> _writeMp4(
  RandomAccessFile source,
  int fileLength,
  File target, {
  String? title,
  String? artist,
  String? album,
  Uint8List? artworkBytes,
  required bool stripArtwork,
}) async {
  final ftyp = await _readRange(source, 0, math.min(8, fileLength));
  if (ftyp.length < 8 || !_startsWithAscii(ftyp, 4, 'ftyp')) return false;

  final topBoxes = <_Mp4BoxRef>[];
  var offset = 0;
  while (offset + 8 <= fileLength) {
    final hdr = await _readRange(
      source,
      offset,
      math.min(16, fileLength - offset),
    );
    if (hdr.length < 8) return false;
    var size = _u32BE(hdr, 0);
    final type = String.fromCharCodes(hdr, 4, 8);
    var headerLen = 8;
    if (size == 1) {
      if (hdr.length < 16) return false;
      size = _u64BE(hdr, 8);
      headerLen = 16;
    } else if (size == 0) {
      size = fileLength - offset;
    }
    if (size < headerLen || offset + size > fileLength) return false;
    topBoxes.add(
      _Mp4BoxRef(type: type, offset: offset, size: size, headerLen: headerLen),
    );
    offset += size;
  }

  final moovIndex = topBoxes.indexWhere((b) => b.type == 'moov');
  final mdatIndex = topBoxes.indexWhere((b) => b.type == 'mdat');
  if (moovIndex < 0) return false;
  final moovRef = topBoxes[moovIndex];
  if (moovRef.size > _maxTagRewriteBytes) return false;

  final moovBody = await _readRange(
    source,
    moovRef.offset + moovRef.headerLen,
    moovRef.size - moovRef.headerLen,
  );

  final updatedMoovBody = _rewriteMp4MoovBody(
    moovBody,
    title: title,
    artist: artist,
    album: album,
    artworkBytes: artworkBytes,
    stripArtwork: stripArtwork,
  );
  if (updatedMoovBody == null) return false;

  var newMoov = _wrapMp4Box('moov', updatedMoovBody);
  final delta = newMoov.length - moovRef.size;
  if (delta != 0 && mdatIndex > moovIndex) {
    // moov precedes mdat (faststart): shift stco/co64 chunk offsets by delta.
    final shifted = _shiftMp4ChunkOffsets(
      Uint8List.sublistView(newMoov, 8),
      delta,
    );
    if (shifted == null) return false;
    newMoov = _wrapMp4Box('moov', shifted);
  }

  final out = target.openWrite();
  try {
    for (var i = 0; i < topBoxes.length; i++) {
      if (i == moovIndex) {
        out.add(newMoov);
      } else {
        final box = topBoxes[i];
        await _copyRange(source, out, box.offset, box.size);
      }
    }
    await out.flush();
  } finally {
    await out.close();
  }
  return true;
}

typedef _Mp4Child = ({String type, Uint8List body});

List<_Mp4Child>? _splitMp4Children(Uint8List bytes) {
  final out = <_Mp4Child>[];
  var pos = 0;
  while (pos + 8 <= bytes.length) {
    var size = _u32BE(bytes, pos);
    final type = String.fromCharCodes(bytes, pos + 4, pos + 8);
    var header = 8;
    if (size == 1 && pos + 16 <= bytes.length) {
      size = _u64BE(bytes, pos + 8);
      header = 16;
    } else if (size == 0) {
      size = bytes.length - pos;
    }
    if (size < header || pos + size > bytes.length) return null;
    out.add((
      type: type,
      body: Uint8List.sublistView(bytes, pos + header, pos + size),
    ));
    pos += size;
  }
  return pos == bytes.length ? out : null;
}

Uint8List? _rewriteMp4MoovBody(
  Uint8List moovBody, {
  String? title,
  String? artist,
  String? album,
  Uint8List? artworkBytes,
  required bool stripArtwork,
}) {
  final moovChildren = _splitMp4Children(moovBody);
  if (moovChildren == null) return null;

  final udtaIndex = moovChildren.indexWhere((c) => c.type == 'udta');
  final oldUdtaBody = udtaIndex >= 0
      ? moovChildren[udtaIndex].body
      : Uint8List(0);
  final udtaChildren = _splitMp4Children(oldUdtaBody);
  if (udtaChildren == null) return null;

  final metaIndex = udtaChildren.indexWhere((c) => c.type == 'meta');
  final oldMetaBody = metaIndex >= 0 ? udtaChildren[metaIndex].body : null;
  final metaVersionFlags = oldMetaBody != null && oldMetaBody.length >= 4
      ? Uint8List.sublistView(oldMetaBody, 0, 4)
      : Uint8List(4);
  final oldMetaInner = oldMetaBody != null && oldMetaBody.length >= 4
      ? Uint8List.sublistView(oldMetaBody, 4)
      : Uint8List(0);
  final metaChildren = _splitMp4Children(oldMetaInner);
  if (metaChildren == null) return null;

  final ilstIndex = metaChildren.indexWhere((c) => c.type == 'ilst');
  final oldIlstBody = ilstIndex >= 0
      ? metaChildren[ilstIndex].body
      : Uint8List(0);
  final ilstChildren = _splitMp4Children(oldIlstBody);
  if (ilstChildren == null) return null;

  final nextIlst = <_Mp4Child>[
    for (final atom in ilstChildren)
      if (!((title != null && atom.type == '\u00A9nam') ||
          (artist != null && atom.type == '\u00A9ART') ||
          (album != null && atom.type == '\u00A9alb') ||
          ((artworkBytes != null || stripArtwork) && atom.type == 'covr')))
        atom,
  ];
  if (title != null) {
    nextIlst.add((
      type: '\u00A9nam',
      body: _encodeMp4DataAtom(1, utf8.encode(title)),
    ));
  }
  if (artist != null) {
    nextIlst.add((
      type: '\u00A9ART',
      body: _encodeMp4DataAtom(1, utf8.encode(artist)),
    ));
  }
  if (album != null) {
    nextIlst.add((
      type: '\u00A9alb',
      body: _encodeMp4DataAtom(1, utf8.encode(album)),
    ));
  }
  if (artworkBytes != null && !stripArtwork) {
    final typeCode = _mp4CoverTypeCode(artworkBytes);
    if (typeCode != null) {
      nextIlst.add((
        type: 'covr',
        body: _encodeMp4DataAtom(typeCode, artworkBytes),
      ));
    }
  }

  final newIlstBody = _joinMp4Children(nextIlst);
  final nextMetaChildren = List<_Mp4Child>.of(metaChildren);
  if (ilstIndex >= 0) {
    nextMetaChildren[ilstIndex] = (type: 'ilst', body: newIlstBody);
  } else {
    nextMetaChildren.add((type: 'ilst', body: newIlstBody));
  }
  final newMetaBody = BytesBuilder(copy: false)
    ..add(metaVersionFlags)
    ..add(_joinMp4Children(nextMetaChildren));

  final nextUdtaChildren = List<_Mp4Child>.of(udtaChildren);
  if (metaIndex >= 0) {
    nextUdtaChildren[metaIndex] = (type: 'meta', body: newMetaBody.takeBytes());
  } else {
    nextUdtaChildren.add((type: 'meta', body: newMetaBody.takeBytes()));
  }
  final newUdtaBody = _joinMp4Children(nextUdtaChildren);

  final nextMoovChildren = List<_Mp4Child>.of(moovChildren);
  if (udtaIndex >= 0) {
    nextMoovChildren[udtaIndex] = (type: 'udta', body: newUdtaBody);
  } else {
    nextMoovChildren.add((type: 'udta', body: newUdtaBody));
  }
  return _joinMp4Children(nextMoovChildren);
}

Uint8List? _shiftMp4ChunkOffsets(Uint8List boxBody, int delta) {
  final children = _splitMp4Children(boxBody);
  if (children == null) return null;
  var changed = false;
  final out = <_Mp4Child>[];
  for (final child in children) {
    switch (child.type) {
      case 'trak' || 'mdia' || 'minf' || 'stbl':
        final nested = _shiftMp4ChunkOffsets(child.body, delta);
        if (nested == null) return null;
        out.add((type: child.type, body: nested));
        changed = true;
      case 'stco':
        if (child.body.length < 8) return null;
        final count = _u32BE(child.body, 4);
        if (8 + count * 4 > child.body.length) return null;
        final updated = Uint8List.fromList(child.body);
        for (var i = 0; i < count; i++) {
          final pos = 8 + i * 4;
          final next = _u32BE(updated, pos) + delta;
          if (next < 0 || next > 0xFFFFFFFF) return null;
          _writeU32BE(updated, pos, next);
        }
        out.add((type: 'stco', body: updated));
        changed = true;
      case 'co64':
        if (child.body.length < 8) return null;
        final count = _u32BE(child.body, 4);
        if (8 + count * 8 > child.body.length) return null;
        final updated = Uint8List.fromList(child.body);
        for (var i = 0; i < count; i++) {
          final pos = 8 + i * 8;
          final next = _u64BE(updated, pos) + delta;
          if (next < 0) return null;
          _writeU64BE(updated, pos, next);
        }
        out.add((type: 'co64', body: updated));
        changed = true;
      default:
        out.add(child);
    }
  }
  return changed ? _joinMp4Children(out) : boxBody;
}

Uint8List _encodeMp4DataAtom(int typeFlag, List<int> payload) {
  final out = Uint8List(16 + payload.length);
  _writeU32BE(out, 0, out.length);
  out[4] = 0x64; // d
  out[5] = 0x61; // a
  out[6] = 0x74; // t
  out[7] = 0x61; // a
  _writeU32BE(out, 8, typeFlag & 0xFFFFFF);
  out.setRange(16, out.length, payload);
  return out;
}

Uint8List _wrapMp4Box(String type, Uint8List body) {
  final out = Uint8List(8 + body.length);
  _writeU32BE(out, 0, out.length);
  for (var i = 0; i < 4; i++) {
    out[4 + i] = type.codeUnitAt(i);
  }
  out.setRange(8, out.length, body);
  return out;
}

Uint8List _joinMp4Children(List<_Mp4Child> children) {
  final out = BytesBuilder(copy: false);
  for (final child in children) {
    out.add(_wrapMp4Box(child.type, child.body));
  }
  return out.takeBytes();
}

int? _mp4CoverTypeCode(Uint8List bytes) {
  final mime = _detectImageMime(bytes);
  return switch (mime) {
    'image/jpeg' => 13,
    'image/png' => 14,
    'image/gif' => 12,
    'image/webp' => 0,
    _ => null,
  };
}

// ---------------------------------------------------------------------------
// Shared binary & I/O helpers
// ---------------------------------------------------------------------------

String? _detectImageMime(Uint8List bytes) {
  if (bytes.length < 8) return null;
  if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) {
    return 'image/jpeg';
  }
  if (bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47) {
    return 'image/png';
  }
  if (_startsWithAscii(bytes, 0, 'GIF8')) return 'image/gif';
  if (_startsWithAscii(bytes, 0, 'RIFF') &&
      bytes.length >= 12 &&
      _startsWithAscii(bytes, 8, 'WEBP')) {
    return 'image/webp';
  }
  return null;
}

Future<Uint8List> _readRange(
  RandomAccessFile file,
  int offset,
  int length,
) async {
  if (length <= 0) return Uint8List(0);
  await file.setPosition(offset);
  final out = BytesBuilder(copy: false);
  var remaining = length;
  while (remaining > 0) {
    final chunk = await file.read(math.min(_copyChunkBytes, remaining));
    if (chunk.isEmpty) break;
    out.add(chunk);
    remaining -= chunk.length;
  }
  return out.takeBytes();
}

Future<void> _copyRange(
  RandomAccessFile source,
  IOSink target,
  int offset,
  int length,
) async {
  if (length <= 0) return;
  await source.setPosition(offset);
  var remaining = length;
  while (remaining > 0) {
    final chunk = await source.read(math.min(_copyChunkBytes, remaining));
    if (chunk.isEmpty) break;
    target.add(chunk);
    remaining -= chunk.length;
  }
}

bool _startsWithAscii(Uint8List bytes, int offset, String value) {
  if (offset < 0 || offset + value.length > bytes.length) return false;
  for (var i = 0; i < value.length; i++) {
    if (bytes[offset + i] != value.codeUnitAt(i)) return false;
  }
  return true;
}

int _synchsafe32(Uint8List bytes, int offset) =>
    ((bytes[offset] & 0x7F) << 21) |
    ((bytes[offset + 1] & 0x7F) << 14) |
    ((bytes[offset + 2] & 0x7F) << 7) |
    (bytes[offset + 3] & 0x7F);

void _writeSynchsafe32(Uint8List bytes, int offset, int value) {
  bytes[offset] = (value >> 21) & 0x7F;
  bytes[offset + 1] = (value >> 14) & 0x7F;
  bytes[offset + 2] = (value >> 7) & 0x7F;
  bytes[offset + 3] = value & 0x7F;
}

int _u24BE(Uint8List bytes, int offset) =>
    (bytes[offset] << 16) | (bytes[offset + 1] << 8) | bytes[offset + 2];

void _writeU24BE(Uint8List bytes, int offset, int value) {
  bytes[offset] = (value >> 16) & 0xFF;
  bytes[offset + 1] = (value >> 8) & 0xFF;
  bytes[offset + 2] = value & 0xFF;
}

int _u32BE(Uint8List bytes, int offset) =>
    (bytes[offset] << 24) |
    (bytes[offset + 1] << 16) |
    (bytes[offset + 2] << 8) |
    bytes[offset + 3];

void _writeU32BE(Uint8List bytes, int offset, int value) {
  bytes[offset] = (value >> 24) & 0xFF;
  bytes[offset + 1] = (value >> 16) & 0xFF;
  bytes[offset + 2] = (value >> 8) & 0xFF;
  bytes[offset + 3] = value & 0xFF;
}

int _u64BE(Uint8List bytes, int offset) {
  var value = 0;
  for (var i = 0; i < 8; i++) {
    value = (value << 8) | bytes[offset + i];
  }
  return value;
}

void _writeU64BE(Uint8List bytes, int offset, int value) {
  for (var i = 7; i >= 0; i--) {
    bytes[offset + i] = value & 0xFF;
    value >>= 8;
  }
}

int _u32LE(Uint8List bytes, int offset) =>
    bytes[offset] |
    (bytes[offset + 1] << 8) |
    (bytes[offset + 2] << 16) |
    (bytes[offset + 3] << 24);

void _writeU32LE(Uint8List bytes, int offset, int value) {
  bytes[offset] = value & 0xFF;
  bytes[offset + 1] = (value >> 8) & 0xFF;
  bytes[offset + 2] = (value >> 16) & 0xFF;
  bytes[offset + 3] = (value >> 24) & 0xFF;
}

int _i64LE(Uint8List bytes, int offset) {
  final lo = _u32LE(bytes, offset);
  final hi = _u32LE(bytes, offset + 4);
  return (hi << 32) | lo;
}

void _writeI64LE(Uint8List bytes, int offset, int value) {
  _writeU32LE(bytes, offset, value & 0xFFFFFFFF);
  _writeU32LE(bytes, offset + 4, (value >> 32) & 0xFFFFFFFF);
}
