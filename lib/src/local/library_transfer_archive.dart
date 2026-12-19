part of 'local_library.dart';

// v1: big-endian uint32 JSON length, UTF-8 manifest, then the audio and
// artwork blobs in manifest order. No sender filenames or paths are needed.
const _transferVersion = 1;
const _maxManifestBytes = 32 * 1024 * 1024;
const _maxTransferItems = 100000;
const _maxTransferReferences = 1000000;
const _maxMediaBytes = 8 * 1024 * 1024 * 1024;
const _maxArtworkBytes = 5 * 1024 * 1024;
const _maxTransferBytes = 512 * 1024 * 1024 * 1024;
const _maxTransferTime = 0x1FFFFFFFFFFFFF;
final _transferIdPattern = RegExp(r'^[0-9a-f]{64}$');

typedef _TransferBlob = ({String hash, int size});
typedef _TransferOverride = ({String title, String artist, String? art});
typedef _TransferTrack = ({
  String id,
  String media,
  String audioSig,
  String extension,
  String title,
  String artist,
  String album,
  int durationUs,
  _TransferOverride? override,
  String? decision,
});
typedef _TransferPlaylist = ({
  String device,
  String id,
  String syncId,
  String name,
  int createdAt,
  int updatedAt,
  List<String> tracks,
});
typedef _TransferResult = ({
  List<String> touchedTracks,
  List<String> favorites,
  List<String> queue,
  int? queueIndex,
  int positionMs,
  LibraryTransferSummary summary,
});

final class _TransferManifest {
  const _TransferManifest({
    required this.device,
    required this.media,
    required this.artwork,
    required this.tracks,
    required this.playlists,
    required this.favorites,
    required this.queue,
    required this.queueIndex,
    required this.positionMs,
  });

  final String device;
  final List<_TransferBlob> media;
  final List<_TransferBlob> artwork;
  final List<_TransferTrack> tracks;
  final List<_TransferPlaylist> playlists;
  final List<String> favorites;
  final List<String> queue;
  final int? queueIndex;
  final int positionMs;

  Uint8List encode() {
    final output = _ManifestBytes();
    final encoder = JsonUtf8Encoder().startChunkedConversion(output);
    encoder.add({
      'version': _transferVersion,
      'device': device,
      'media': [
        for (final blob in media) [blob.hash, blob.size],
      ],
      'artwork': [
        for (final blob in artwork) [blob.hash, blob.size],
      ],
      'tracks': [
        for (final track in tracks)
          {
            'id': track.id,
            'media': track.media,
            if (track.audioSig.isNotEmpty) 'audioSig': track.audioSig,
            'extension': track.extension,
            'title': track.title,
            'artist': track.artist,
            'album': track.album,
            'durationUs': track.durationUs,
            'override': switch (track.override) {
              final value? => [value.title, value.artist, value.art],
              null => null,
            },
            'decision': track.decision,
          },
      ],
      'playlists': [
        for (final playlist in playlists)
          {
            'device': playlist.device,
            'id': playlist.id,
            if (playlist.syncId.isNotEmpty) 'syncId': playlist.syncId,
            'name': playlist.name,
            'createdAt': playlist.createdAt,
            'updatedAt': playlist.updatedAt,
            'tracks': playlist.tracks,
          },
      ],
      'favorites': favorites,
      'queue': queue,
      'queueIndex': queueIndex,
      'positionMs': positionMs,
    });
    encoder.close();
    return output.bytes.takeBytes();
  }

  static _TransferManifest decode(Uint8List bytes) {
    final root = _archiveObject(jsonDecode(utf8.decode(bytes)), const {
      'version',
      'device',
      'media',
      'artwork',
      'tracks',
      'playlists',
      'favorites',
      'queue',
      'queueIndex',
      'positionMs',
    });
    if (_archiveInt(root['version'], _maxTransferTime) != _transferVersion) {
      throw const FormatException('Unsupported library transfer version.');
    }
    var payloadBytes = 0;
    List<_TransferBlob> readBlobs(Object? value, int maxSize) {
      final blobs = <_TransferBlob>[];
      final hashes = <String>{};
      for (final blob in _archiveList(value)) {
        final fields = _archiveList(blob, max: 2);
        if (fields.length != 2) _invalidArchive();
        final hash = _archiveId(fields[0]);
        if (!hashes.add(hash)) _invalidArchive();
        final size = _archiveInt(fields[1], maxSize);
        if (size == 0) _invalidArchive();
        payloadBytes += size;
        if (payloadBytes > _maxTransferBytes) _invalidArchive();
        blobs.add((hash: hash, size: size));
      }
      return blobs;
    }

    final media = readBlobs(root['media'], _maxMediaBytes);
    final artwork = readBlobs(root['artwork'], _maxArtworkBytes);
    final mediaHashes = {for (final blob in media) blob.hash};
    final artHashes = {for (final blob in artwork) blob.hash};
    final knownMedia = <String>{};
    final knownArtwork = <String>{};
    final trackIds = <String>{};
    final tracks = <_TransferTrack>[];
    for (final value in _archiveList(root['tracks'])) {
      final row = _archiveObject(
        value,
        const {
          'id',
          'media',
          'extension',
          'title',
          'artist',
          'album',
          'durationUs',
          'override',
          'decision',
        },
        optional: const {'audioSig'},
      );
      final id = _archiveId(row['id']);
      final hash = _archiveId(row['media']);
      final rawAudioSig = row['audioSig'];
      final audioSig = rawAudioSig == null ? '' : _archiveText(rawAudioSig);
      final extension = row['extension'];
      if (!trackIds.add(id) ||
          !mediaHashes.contains(hash) ||
          audioSig.length > 128 ||
          extension is! String ||
          !supportedAudioExtensions.contains(extension)) {
        _invalidArchive();
      }
      knownMedia.add(hash);
      _TransferOverride? override;
      final overrideField = row['override'];
      if (overrideField != null) {
        final fields = _archiveList(overrideField, max: 3);
        if (fields.length != 3) _invalidArchive();
        final art = fields[2] == null ? null : _archiveId(fields[2]);
        if (art != null) {
          if (!artHashes.contains(art)) _invalidArchive();
          knownArtwork.add(art);
        }
        override = (
          title: _archiveText(fields[0]),
          artist: _archiveText(fields[1]),
          art: art,
        );
      }
      final decision = row['decision'];
      if (decision != null && decision != 'keep' && decision != 'hidden') {
        _invalidArchive();
      }
      tracks.add((
        id: id,
        media: hash,
        audioSig: audioSig,
        extension: extension,
        title: _archiveText(row['title']),
        artist: _archiveText(row['artist']),
        album: _archiveText(row['album']),
        durationUs: _archiveInt(row['durationUs'], _maxTransferTime),
        override: override,
        decision: decision as String?,
      ));
    }
    if (knownMedia.length != media.length ||
        knownArtwork.length != artwork.length) {
      _invalidArchive();
    }

    var referenceCount = 0;
    List<String> readRefs(Object? value, {required bool unique}) {
      final fields = _archiveList(value, max: _maxTransferReferences);
      referenceCount += fields.length;
      if (referenceCount > _maxTransferReferences) _invalidArchive();
      final refs = <String>[];
      final seen = unique ? <String>{} : null;
      for (final field in fields) {
        final id = _archiveId(field);
        if (!trackIds.contains(id) || seen?.add(id) == false) _invalidArchive();
        refs.add(id);
      }
      return refs;
    }

    final playlists = <_TransferPlaylist>[];
    final playlistIds = <(String, String)>{};
    for (final value in _archiveList(root['playlists'])) {
      final row = _archiveObject(
        value,
        const {'device', 'id', 'name', 'createdAt', 'updatedAt', 'tracks'},
        optional: const {'syncId'},
      );
      final device = _archiveId(row['device']);
      final id = _archiveId(row['id']);
      final rawSyncId = row['syncId'];
      final syncId = rawSyncId == null ? '' : _archiveText(rawSyncId).trim();
      final name = _archiveText(row['name']);
      if (!playlistIds.add((device, id)) ||
          name.trim().isEmpty ||
          syncId.length > 256) {
        _invalidArchive();
      }
      playlists.add((
        device: device,
        id: id,
        syncId: syncId,
        name: name,
        createdAt: _archiveInt(row['createdAt'], _maxTransferTime),
        updatedAt: _archiveInt(row['updatedAt'], _maxTransferTime),
        tracks: readRefs(row['tracks'], unique: true),
      ));
    }
    final favorites = readRefs(root['favorites'], unique: true);
    final queue = readRefs(root['queue'], unique: false);
    final queueIndex = root['queueIndex'] == null
        ? null
        : _archiveInt(root['queueIndex'], queue.length - 1);
    final positionMs = _archiveInt(root['positionMs'], _maxTransferTime);
    if (queueIndex == null && positionMs != 0) _invalidArchive();
    return _TransferManifest(
      device: _archiveId(root['device']),
      media: media,
      artwork: artwork,
      tracks: tracks,
      playlists: playlists,
      favorites: favorites,
      queue: queue,
      queueIndex: queueIndex,
      positionMs: positionMs,
    );
  }
}

final class _ManifestBytes implements Sink<List<int>> {
  final bytes = BytesBuilder(copy: false);

  @override
  void add(List<int> data) {
    if (bytes.length + data.length > _maxManifestBytes) _invalidArchive();
    bytes.add(data);
  }

  @override
  void close() {}
}

Uint8List _encodeBlobSelection({
  required List<int> media,
  required List<int> artwork,
}) => utf8.encode(jsonEncode({'media': media, 'artwork': artwork}));

({List<int> media, List<int> artwork}) _decodeBlobSelection(
  Uint8List bytes, {
  required int mediaCount,
  required int artworkCount,
}) {
  final root = _archiveObject(jsonDecode(utf8.decode(bytes)), const {
    'media',
    'artwork',
  });
  List<int> readIndices(Object? value, int limit) {
    final list = _archiveList(value, max: limit);
    final indices = <int>[];
    var previous = -1;
    for (final item in list) {
      if (item is! int || item <= previous || item >= limit) {
        _invalidArchive();
      }
      indices.add(item);
      previous = item;
    }
    return indices;
  }

  return (
    media: readIndices(root['media'], mediaCount),
    artwork: readIndices(root['artwork'], artworkCount),
  );
}

Never _invalidArchive() =>
    throw const FormatException('Invalid library transfer manifest.');

Map<String, dynamic> _archiveObject(
  Object? value,
  Set<String> keys, {
  Set<String> optional = const {},
}) {
  if (value is! Map<String, dynamic> || !keys.every(value.containsKey)) {
    _invalidArchive();
  }
  for (final key in value.keys) {
    if (!keys.contains(key) && !optional.contains(key)) {
      _invalidArchive();
    }
  }
  return value;
}

List<dynamic> _archiveList(Object? value, {int max = _maxTransferItems}) {
  if (value is! List<dynamic> || value.length > max) _invalidArchive();
  return value;
}

String _archiveText(Object? value) {
  if (value is! String || value.length > 8192 || value.contains('\u0000')) {
    _invalidArchive();
  }
  return value;
}

int _archiveInt(Object? value, int max) {
  if (value is! int || value < 0 || value > max) _invalidArchive();
  return value;
}

String _archiveId(Object? value) {
  if (value is! String ||
      value.length != 64 ||
      !_transferIdPattern.hasMatch(value)) {
    _invalidArchive();
  }
  return value;
}

final class _TransferDigest implements Sink<Digest> {
  late final ByteConversionSink input = sha256.startChunkedConversion(this);
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

/// Stream reads are bounded by the current input chunk, even for large files.
final class _TransferReader {
  _TransferReader(Stream<List<int>> data) : _chunks = StreamIterator(data);

  final StreamIterator<List<int>> _chunks;
  List<int> _chunk = const [];
  int _offset = 0;

  Future<bool> _advance() async {
    while (_offset == _chunk.length) {
      if (!await _chunks.moveNext()) return false;
      _chunk = _chunks.current;
      _offset = 0;
      if (_chunk is! Uint8List &&
          _chunk.any((byte) => byte < 0 || byte > 255)) {
        throw const FormatException('Invalid bytes in library transfer.');
      }
    }
    return true;
  }

  Future<Uint8List> _readBytes(int length) async {
    final bytes = Uint8List(length);
    var written = 0;
    while (written < length) {
      if (!await _advance()) {
        throw const FormatException('Incomplete library transfer.');
      }
      final count = min(length - written, _chunk.length - _offset);
      bytes.setRange(written, written + count, _chunk, _offset);
      _offset += count;
      written += count;
    }
    return bytes;
  }

  Future<_TransferManifest> readManifest() async {
    final header = await _readBytes(4);
    final length = ByteData.sublistView(header).getUint32(0);
    if (length == 0 || length > _maxManifestBytes) _invalidArchive();
    return _TransferManifest.decode(await _readBytes(length));
  }

  Future<void> readBlob(
    File file,
    _TransferBlob blob, {
    required void Function() checkCancelled,
    void Function(int bytes)? onBytes,
  }) async {
    final hash = _TransferDigest();
    final output = await file.open(mode: FileMode.writeOnly);
    try {
      var remaining = blob.size;
      while (remaining > 0) {
        if (!await _advance()) {
          throw const FormatException('Incomplete library transfer.');
        }
        checkCancelled();
        final count = min(remaining, _chunk.length - _offset);
        final end = _offset + count;
        hash.input.addSlice(_chunk, _offset, end, false);
        await output.writeFrom(_chunk, _offset, end);
        _offset = end;
        remaining -= count;
        onBytes?.call(count);
      }
      hash.input.close();
      if (hash.value.toString() != blob.hash) {
        throw const FormatException(
          'Library transfer file failed SHA-256 verification.',
        );
      }
      await output.flush();
    } finally {
      await output.close();
    }
  }

  Future<void> expectEnd() async {
    if (await _advance()) {
      throw const FormatException('Unexpected data after library transfer.');
    }
  }

  Future<void> cancel() => _chunks.cancel();
}
