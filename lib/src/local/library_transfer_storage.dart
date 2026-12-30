part of 'local_library.dart';

const _transferDirectoryName = 'transferred_music';
const _transferFolderLabel = 'Transferred Music';

typedef _HashedFile = ({_TransferBlob blob, FileStat stat});
typedef _CheckedTransferPath = ({(int, int) catalog, _HashedFile? file});
typedef _TransferCandidate = ({String path, FileStat stat});
typedef _TransferTarget = ({
  _TransferTrack track,
  _TransferCandidate? existing,
  bool matchedByAudioSig,
  File? stagedMedia,
  String path,
  File? stagedArt,
  FileStat? reusedArtwork,
  String artworkPath,
  String albumArtist,
  String artistsJson,
});
typedef _OutgoingBlob = ({_TransferBlob blob, File file, String label});
typedef _OutgoingTransfer = ({
  Uint8List manifest,
  List<_OutgoingBlob> media,
  List<_OutgoingBlob> artwork,
  int trackCount,
  int playlistsCount,
  int favoritesCount,
  bool queueRestored,
  Map<String, ({String title, String? artist})> mediaTracks,
});
typedef _ReusedArtwork = ({String path, FileStat stat});

bool _usableTransferTitle(String title) {
  final trimmed = title.trim();
  return trimmed.isNotEmpty && !_isTransferPlaceholder(trimmed);
}

final class _ProgressEmitter {
  _ProgressEmitter(this._callback);

  final void Function(LibraryTransferProgress progress)? _callback;
  final Stopwatch _clock = Stopwatch()..start();
  int _lastMs = -1000;
  LibraryTransferPhase? _lastPhase;

  void emit(LibraryTransferProgress progress, {bool force = false}) {
    final callback = _callback;
    if (callback == null) return;
    final now = _clock.elapsedMilliseconds;
    if (!force && _lastPhase == progress.phase && now - _lastMs < 65) {
      return;
    }
    _lastPhase = progress.phase;
    _lastMs = now;
    callback(progress);
  }
}

final class _LibraryTransferStore {
  _LibraryTransferStore(
    this._library, {
    bool Function()? isCancelled,
    void Function(LibraryTransferProgress progress)? onProgress,
    this.preserveSyncState = false,
  }) : _isCancelled = isCancelled,
       _progress = _ProgressEmitter(onProgress);

  final LocalLibraryController _library;
  final bool Function()? _isCancelled;
  final _ProgressEmitter _progress;
  final bool preserveSyncState;
  bool _cancelled = false;
  _TransferReader? _reader;
  Completer<void>? _publishing;

  bool _isAudioSigTombstoned(String audioSig) {
    if (!preserveSyncState || audioSig.isEmpty) return false;
    final state = _library.syncEngine.stateFor(
      SyncOpKind.trackDelete,
      'sig:$audioSig',
    );
    return state?.payload['deleted'] == true;
  }

  bool _isPlaylistTombstoned(String syncId) {
    if (!preserveSyncState || syncId.isEmpty) return false;
    final state = _library.syncEngine.stateFor(SyncOpKind.playlist, syncId);
    return state?.payload['deleted'] == true;
  }

  Future<void>? get scanBarrier => _publishing?.future;

  Database get _db => _library._db;
  Directory get _parent => _library._customArtworkDir.parent.absolute;

  void _requireOpen() {
    if (_library._disposed) throw StateError('The local library is closed.');
    if (_cancelled || (_isCancelled?.call() ?? false)) {
      throw StateError('Library transfer was cancelled.');
    }
  }

  Future<void> cancel() async {
    _cancelled = true;
    await _reader?.cancel();
  }

  String _deviceSecret() {
    _db.execute('''
      INSERT OR IGNORE INTO local_meta (key, value)
      VALUES ('transfer_secret', lower(hex(randomblob(32))))
    ''');
    return _db
            .select(
              "SELECT value FROM local_meta WHERE key = 'transfer_secret'",
            )
            .single['value']
        as String;
  }

  Stream<List<int>> export({
    required List<String> favorites,
    required List<String> queue,
    required int? queueIndex,
    required int positionMs,
  }) async* {
    final exchange = exportDelta(
      favorites: favorites,
      queue: queue,
      queueIndex: queueIndex,
      positionMs: positionMs,
    );
    yield* exchange.head;
    yield* exchange.tail(null);
  }

  ({
    Stream<List<int>> head,
    Stream<List<int>> Function(Uint8List? request) tail,
    Future<LibraryTransferSummary> summary,
  })
  exportDelta({
    required List<String> favorites,
    required List<String> queue,
    required int? queueIndex,
    required int positionMs,
    Set<String>? trackPaths,
  }) {
    final outgoing = _prepareExport(
      favorites,
      queue,
      queueIndex,
      positionMs,
      trackPaths,
    );
    final summary = Completer<LibraryTransferSummary>();
    summary.future.ignore();
    Stream<List<int>> head() async* {
      final ready = outgoing.then(
        (_) => true,
        onError: (Object _, StackTrace _) => true,
      );
      try {
        // Transport interprets empty chunks as authenticated progress; they are
        // not part of the archive and also work with direct stream consumers.
        while (true) {
          final tick = Completer<bool>();
          final timer = Timer(
            const Duration(seconds: 5),
            () => tick.complete(false),
          );
          final complete = await Future.any([ready, tick.future]);
          timer.cancel();
          if (complete) break;
          yield const <int>[];
        }
        final archive = await outgoing;
        _progress.emit(
          const LibraryTransferProgress(
            phase: LibraryTransferPhase.sendingManifest,
          ),
          force: true,
        );
        final header = ByteData(4)..setUint32(0, archive.manifest.length);
        yield header.buffer.asUint8List();
        yield archive.manifest;
        _progress.emit(
          const LibraryTransferProgress(
            phase: LibraryTransferPhase.awaitingRequest,
          ),
          force: true,
        );
      } catch (error, stackTrace) {
        _cancelled = true;
        if (!summary.isCompleted) summary.completeError(error, stackTrace);
        rethrow;
      }
    }

    Stream<List<int>> tail(Uint8List? request) async* {
      try {
        final archive = await outgoing;
        final selection = request == null
            ? null
            : _decodeBlobSelection(
                request,
                mediaCount: archive.media.length,
                artworkCount: archive.artwork.length,
              );
        final mediaIndices =
            selection?.media ??
            [for (var i = 0; i < archive.media.length; i++) i];
        final artIndices =
            selection?.artwork ??
            [for (var i = 0; i < archive.artwork.length; i++) i];
        final totalFiles = mediaIndices.length + artIndices.length;
        var totalBytes = 0;
        for (final i in mediaIndices) {
          totalBytes += archive.media[i].blob.size;
        }
        for (final i in artIndices) {
          totalBytes += archive.artwork[i].blob.size;
        }
        var completedFiles = 0;
        var transferredBytes = 0;
        if (totalFiles == 0) {
          _progress.emit(
            const LibraryTransferProgress(
              phase: LibraryTransferPhase.transferring,
              completedItems: 0,
              totalItems: 0,
              transferredBytes: 0,
              totalBytes: 0,
            ),
            force: true,
          );
        }
        final sentChanges = <LibraryTransferChange>[];
        for (final i in mediaIndices) {
          _requireOpen();
          final item = archive.media[i];
          final meta = archive.mediaTracks[item.blob.hash];
          if (meta != null) {
            sentChanges.add(
              LibraryTransferChange(
                kind: LibraryTransferChangeKind.addedTrack,
                title: meta.title,
                detail: meta.artist,
              ),
            );
          }
          _progress.emit(
            LibraryTransferProgress(
              phase: LibraryTransferPhase.transferring,
              completedItems: completedFiles,
              totalItems: totalFiles,
              transferredBytes: transferredBytes,
              totalBytes: totalBytes,
              currentItem: item.label,
            ),
            force: true,
          );
          yield* _sendTransferFile(
            item.file,
            item.blob,
            onBytes: (count) {
              transferredBytes += count;
              _progress.emit(
                LibraryTransferProgress(
                  phase: LibraryTransferPhase.transferring,
                  completedItems: completedFiles,
                  totalItems: totalFiles,
                  transferredBytes: transferredBytes,
                  totalBytes: totalBytes,
                  currentItem: item.label,
                ),
              );
            },
          );
          completedFiles++;
          _progress.emit(
            LibraryTransferProgress(
              phase: LibraryTransferPhase.transferring,
              completedItems: completedFiles,
              totalItems: totalFiles,
              transferredBytes: transferredBytes,
              totalBytes: totalBytes,
              currentItem: item.label,
            ),
            force: true,
          );
        }
        for (final i in artIndices) {
          _requireOpen();
          final item = archive.artwork[i];
          _progress.emit(
            LibraryTransferProgress(
              phase: LibraryTransferPhase.transferring,
              completedItems: completedFiles,
              totalItems: totalFiles,
              transferredBytes: transferredBytes,
              totalBytes: totalBytes,
              currentItem: item.label,
            ),
            force: true,
          );
          yield* _sendTransferFile(
            item.file,
            item.blob,
            onBytes: (count) {
              transferredBytes += count;
              _progress.emit(
                LibraryTransferProgress(
                  phase: LibraryTransferPhase.transferring,
                  completedItems: completedFiles,
                  totalItems: totalFiles,
                  transferredBytes: transferredBytes,
                  totalBytes: totalBytes,
                  currentItem: item.label,
                ),
              );
            },
          );
          completedFiles++;
          _progress.emit(
            LibraryTransferProgress(
              phase: LibraryTransferPhase.transferring,
              completedItems: completedFiles,
              totalItems: totalFiles,
              transferredBytes: transferredBytes,
              totalBytes: totalBytes,
              currentItem: item.label,
            ),
            force: true,
          );
        }
        _progress.emit(
          const LibraryTransferProgress(phase: LibraryTransferPhase.committing),
          force: true,
        );
        if (!summary.isCompleted) {
          summary.complete(
            LibraryTransferSummary(
              received: false,
              totalTracks: archive.trackCount,
              transferredFiles: totalFiles,
              skippedFiles:
                  (archive.media.length - mediaIndices.length) +
                  (archive.artwork.length - artIndices.length),
              transferredBytes: totalBytes,
              addedTracks: 0,
              updatedTracks: 0,
              updatedPlaylists: 0,
              playlistsCount: archive.playlistsCount,
              favoritesCount: archive.favoritesCount,
              queueRestored: archive.queueRestored,
              changes: sentChanges,
            ),
          );
        }
      } catch (error, stackTrace) {
        if (!summary.isCompleted) summary.completeError(error, stackTrace);
        rethrow;
      } finally {
        _cancelled = true;
      }
    }

    return (head: head(), tail: tail, summary: summary.future);
  }

  Future<_OutgoingTransfer> _prepareExport(
    List<String> favorites,
    List<String> queue,
    int? queueIndex,
    int positionMs,
    Set<String>? trackPaths,
  ) async {
    _requireOpen();
    await _library._activeScan?.catchError((Object _) {});
    _requireOpen();
    _archiveInt(positionMs, _maxTransferTime);
    if (queueIndex != null) _archiveInt(queueIndex, queue.length - 1);
    if (favorites.length + queue.length > _maxTransferReferences) {
      _invalidArchive();
    }

    final secret = utf8.encode(_deviceSecret());
    final device = sha256.convert(secret).toString();
    final ids = Hmac(sha256, secret);
    // These SQLite snapshots don't span any await or depend on the filtered UI.
    final allRows = _db.select(
      '''
      SELECT t.path, t.folder_path, t.title, t.artist, t.album, t.album_artist,
        t.artists_json, t.duration_us, t.size, t.mtime_ms, t.audio_sig,
        o.title AS override_title, o.artist AS override_artist, o.artwork_path,
        d.decision, d.group_key, m.path IS NOT NULL AS is_managed
      FROM local_track t
      LEFT JOIN local_track_override o ON t.path = o.path
      LEFT JOIN local_duplicate_decision d ON t.path = d.path
      LEFT JOIN local_transfer_media m ON t.path = m.path
      ORDER BY t.path LIMIT ?
    ''',
      [_maxTransferItems + 1],
    );
    if (allRows.length > _maxTransferItems) _invalidArchive();
    final rows = trackPaths == null
        ? allRows
        : <Row>[
            for (final row in allRows)
              if (trackPaths.contains(row['path'] as String)) row,
          ];
    final playlistRows = trackPaths == null
        ? _db.select(
            '''
            SELECT p.*, x.origin_device, x.origin_id FROM user_playlist p
            LEFT JOIN local_transfer_playlist x ON p.id = x.playlist_id
            ORDER BY p.created_at, p.id LIMIT ?
          ''',
            [_maxTransferItems + 1],
          )
        : <Row>[];
    final memberships = trackPaths == null
        ? _db.select(
            '''
            SELECT playlist_id, track_key FROM user_playlist_track
            ORDER BY playlist_id, position, added_at LIMIT ?
          ''',
            [_maxTransferReferences + 1],
          )
        : <Row>[];
    if (playlistRows.length > _maxTransferItems ||
        memberships.length > _maxTransferReferences) {
      _invalidArchive();
    }

    final exportCandidates = <DuplicateCandidate>[];
    final decisions = <String, DuplicateDecision>{};
    final rowAudioSigByPath = <String, String>{};
    final rowGroupKeyByPath = <String, String>{};
    for (final row in rows) {
      final path = row['path'] as String;
      if (!isSupportedAudioPath(path)) continue;
      final decision = row['decision'] as String?;
      if (decision == 'hidden') {
        decisions[path] = DuplicateDecision.hidden;
      } else if (decision == 'keep') {
        decisions[path] = DuplicateDecision.keep;
      }
      final groupKey = row['group_key'] as String?;
      if (groupKey != null && groupKey.isNotEmpty) {
        rowGroupKeyByPath[path] = groupKey;
      }
      final audioSig = row['audio_sig'] as String;
      rowAudioSigByPath[path] = audioSig;
      final overrideTitle = row['override_title'] as String?;
      final overrideArtist = row['override_artist'] as String?;
      final title = overrideTitle != null && overrideTitle.isNotEmpty
          ? overrideTitle
          : row['title'] as String;
      final artist = overrideArtist ?? (row['artist'] as String);
      exportCandidates.add(
        DuplicateCandidate(
          path: path,
          size: row['size'] as int,
          mtimeMs: row['mtime_ms'] as int,
          audioSig: audioSig,
          track: LocalLibraryController._toTrack(
            path: path,
            folderPath: row['folder_path'] as String,
            title: title,
            artist: artist,
            album: row['album'] as String,
            albumArtist:
                overrideArtist != null && overrideArtist != row['artist']
                ? ''
                : row['album_artist'] as String,
            artists: overrideArtist != null && overrideArtist != row['artist']
                ? const []
                : LocalLibraryController._decodeArtistsJson(
                    row['artists_json'] as String,
                  ),
            durationUs: row['duration_us'] as int,
          ),
        ),
      );
    }
    final duplicateAnalysis = analyzeLibraryDuplicates(
      candidates: exportCandidates,
      decisions: decisions,
    );
    final hiddenPaths = <String>{
      for (final item in exportCandidates)
        if (decisions[item.path] == DuplicateDecision.hidden ||
            duplicateAnalysis.autoHiddenPaths.contains(item.path))
          item.path,
    };
    final visibleByAudioSig = <String, String>{};
    final visibleByGroupKey = <String, String>{};
    final visibleBySemantic = <String, String>{};
    for (final item in exportCandidates) {
      if (hiddenPaths.contains(item.path)) continue;
      if (item.audioSig.isNotEmpty) {
        visibleByAudioSig.putIfAbsent(item.audioSig, () => item.path);
      }
      final groupKey = rowGroupKeyByPath[item.path];
      if (groupKey != null) {
        visibleByGroupKey.putIfAbsent(groupKey, () => item.path);
      }
      final semantic = buildSemanticDuplicateKey(item.track, item.path);
      if (semantic != null) {
        visibleBySemantic.putIfAbsent(semantic, () => item.path);
      }
    }
    final canonicalForHidden = <String, String>{};
    if (hiddenPaths.isNotEmpty) {
      for (final item in exportCandidates) {
        if (!hiddenPaths.contains(item.path)) continue;
        String? replacement;
        if (item.audioSig.isNotEmpty) {
          replacement = visibleByAudioSig[item.audioSig];
        }
        replacement ??= switch (rowGroupKeyByPath[item.path]) {
          final gk? => visibleByGroupKey[gk],
          null => null,
        };
        if (replacement == null) {
          final semantic = buildSemanticDuplicateKey(item.track, item.path);
          if (semantic != null) replacement = visibleBySemantic[semantic];
        }
        if (replacement != null) canonicalForHidden[item.path] = replacement;
      }
    }

    final favoriteKeys = trackPaths != null
        ? const <String>{}
        : {..._library.favoritePaths, ...favorites};
    final queueKeys = trackPaths != null
        ? const <String>[]
        : List<String>.of(queue);
    final media = <String, _OutgoingBlob>{};
    final artwork = <String, _OutgoingBlob>{};
    final mediaTracks = <String, ({String title, String? artist})>{};
    final trackIds = <String, String>{};
    final tracks = <_TransferTrack>[];
    var payloadBytes = 0;

    _progress.emit(
      LibraryTransferProgress(
        phase: LibraryTransferPhase.preparing,
        completedItems: 0,
        totalItems: rows.length,
      ),
      force: true,
    );

    var processedRows = 0;
    for (final row in rows) {
      _requireOpen();
      processedRows++;
      final path = row['path'] as String;
      if (!isSupportedAudioPath(path) || hiddenPaths.contains(path)) continue;
      final fileName = _folderBasename(path);
      _progress.emit(
        LibraryTransferProgress(
          phase: LibraryTransferPhase.preparing,
          completedItems: processedRows - 1,
          totalItems: rows.length,
          currentItem: fileName,
        ),
      );
      final file = File(path);
      final hashed = await _hashTransferFile(
        file,
        maxSize: _maxMediaBytes,
        checkCancelled: _requireOpen,
      );
      if (hashed == null) continue; // An unavailable or stale catalog entry.
      if (payloadBytes > _maxTransferBytes) _invalidArchive();
      final id = ids.convert(utf8.encode('track\u0000$path')).toString();
      trackIds[path] = id;
      _TransferOverride? override;
      String? pendingArtHash;
      if (row['override_title'] != null) {
        String? artHash;
        final artworkPath = row['artwork_path'] as String;
        if (artworkPath.isNotEmpty) {
          final artFile = File(artworkPath);
          final art = await _hashTransferFile(
            artFile,
            maxSize: _maxArtworkBytes,
            checkCancelled: _requireOpen,
          );
          if (art != null) {
            artHash = art.blob.hash;
            pendingArtHash = artHash;
            if (!artwork.containsKey(artHash)) {
              if (!await _validTransferArtwork(artFile)) {
                throw const FormatException(
                  'Invalid custom artwork in the local library.',
                );
              }
              artwork[artHash] = (
                blob: art.blob,
                file: artFile,
                label: _folderBasename(artworkPath),
              );
              payloadBytes += art.blob.size;
            }
          }
        }
        override = (
          title: _archiveText(row['override_title']),
          artist: _archiveText(row['override_artist']),
          art: artHash,
        );
      }
      if (payloadBytes > _maxTransferBytes) _invalidArchive();
      // A file can be edited between scans. Send tags that describe the bytes
      // being sent, while preserving the separately stored user overrides.
      final unchangedStat =
          row['size'] == hashed.stat.size &&
          row['mtime_ms'] == hashed.stat.modified.millisecondsSinceEpoch;
      final reread = unchangedStat ? null : await _library._readMetadata(path);
      final existingAudioSig = row['audio_sig'] as String;
      final audioSig = unchangedStat && existingAudioSig.isNotEmpty
          ? existingAudioSig
          : (hashed.stat.size >= 256
                ? await computeAudioContentSignature(path)
                : '');
      final duration =
          reread?.duration.inMicroseconds ?? row['duration_us'] as int;
      // Copying a legacy managed file can change its mtime without changing
      // its audio. Its generated filename must not replace catalog metadata.
      final keepCatalogTitle =
          reread != null &&
          row['is_managed'] == 1 &&
          audioSig.isNotEmpty &&
          audioSig == existingAudioSig &&
          _isTransferFilename(path, reread.title) &&
          _usableTransferTitle(row['title'] as String);
      final tagTitle = _archiveText(
        keepCatalogTitle ? row['title'] : reread?.title ?? row['title'],
      );
      final rereadArtist = reread?.artist;
      final tagArtist = _archiveText(
        keepCatalogTitle && rereadArtist == ''
            ? row['artist']
            : rereadArtist ?? row['artist'],
      );
      final rereadAlbum = reread?.album;
      final tagAlbum = _archiveText(
        keepCatalogTitle && rereadAlbum == ''
            ? row['album']
            : rereadAlbum ?? row['album'],
      );
      final displayTitle = (override?.title ?? tagTitle).trim();
      final displayArtist = (override?.artist ?? tagArtist).trim();
      final label = displayTitle.isEmpty
          ? fileName
          : (displayArtist.isEmpty
                ? displayTitle
                : '$displayArtist — $displayTitle');
      if (!media.containsKey(hashed.blob.hash)) {
        media[hashed.blob.hash] = (blob: hashed.blob, file: file, label: label);
        mediaTracks[hashed.blob.hash] = (
          title: displayTitle.isEmpty ? fileName : displayTitle,
          artist: displayArtist.isEmpty ? null : displayArtist,
        );
        payloadBytes += hashed.blob.size;
      }
      if (pendingArtHash != null && artwork.containsKey(pendingArtHash)) {
        final existingArt = artwork[pendingArtHash]!;
        if (existingArt.label == _folderBasename(existingArt.file.path)) {
          artwork[pendingArtHash] = (
            blob: existingArt.blob,
            file: existingArt.file,
            label: displayTitle.isEmpty ? fileName : displayTitle,
          );
        }
      }
      if (payloadBytes > _maxTransferBytes) _invalidArchive();
      tracks.add((
        id: id,
        media: hashed.blob.hash,
        audioSig: audioSig,
        extension: path.substring(path.lastIndexOf('.')).toLowerCase(),
        title: tagTitle,
        artist: tagArtist,
        album: tagAlbum,
        durationUs: _archiveInt(max(0, duration), _maxTransferTime),
        override: override,
        decision: row['decision'] as String?,
      ));
    }
    _progress.emit(
      LibraryTransferProgress(
        phase: LibraryTransferPhase.preparing,
        completedItems: rows.length,
        totalItems: rows.length,
      ),
      force: true,
    );

    String? resolveExportTrackId(String rawPath) {
      final direct = trackIds[rawPath];
      if (direct != null) return direct;
      final canonical = canonicalForHidden[rawPath];
      return canonical == null ? null : trackIds[canonical];
    }

    final playlistTracks = <String, List<String>>{};
    final playlistSeen = <String, Set<String>>{};
    var referenceCount = 0;
    for (final row in memberships) {
      final trackId = resolveExportTrackId(row['track_key'] as String);
      if (trackId == null) continue;
      final playlistId = row['playlist_id'] as String;
      final seen = playlistSeen[playlistId] ??= <String>{};
      if (!seen.add(trackId)) continue;
      (playlistTracks[playlistId] ??= []).add(trackId);
      referenceCount++;
    }
    final playlists = <_TransferPlaylist>[];
    for (final row in playlistRows) {
      final localId = row['id'] as String;
      playlists.add((
        device: (row['origin_device'] as String?) ?? device,
        id:
            (row['origin_id'] as String?) ??
            ids.convert(utf8.encode('playlist\u0000$localId')).toString(),
        syncId: localId,
        name: _archiveText(row['name']),
        createdAt: _archiveInt(row['created_at'], _maxTransferTime),
        updatedAt: _archiveInt(row['updated_at'], _maxTransferTime),
        tracks: playlistTracks[localId] ?? const [],
      ));
    }
    final selectedFavorites = <String>[];
    final seenFavorites = <String>{};
    for (final path in favoriteKeys) {
      final trackId = resolveExportTrackId(path);
      if (trackId != null && seenFavorites.add(trackId)) {
        selectedFavorites.add(trackId);
      }
    }
    final selectedQueue = <String>[];
    int? selectedQueueIndex;
    for (var i = 0; i < queueKeys.length; i++) {
      final id = resolveExportTrackId(queueKeys[i]);
      if (id == null) continue;
      if (i == queueIndex) selectedQueueIndex = selectedQueue.length;
      selectedQueue.add(id);
    }
    referenceCount += selectedFavorites.length + selectedQueue.length;
    if (referenceCount > _maxTransferReferences) _invalidArchive();

    final manifest = _TransferManifest(
      device: device,
      media: [for (final item in media.values) item.blob],
      artwork: [for (final item in artwork.values) item.blob],
      tracks: tracks,
      playlists: playlists,
      favorites: selectedFavorites,
      queue: selectedQueue,
      queueIndex: selectedQueueIndex,
      positionMs: selectedQueueIndex == null ? 0 : positionMs,
    ).encode();
    return (
      manifest: manifest,
      media: media.values.toList(growable: false),
      artwork: artwork.values.toList(growable: false),
      trackCount: tracks.length,
      playlistsCount: playlists.length,
      favoritesCount: selectedFavorites.length,
      queueRestored: selectedQueue.isNotEmpty,
      mediaTracks: mediaTracks,
    );
  }

  Future<_TransferResult> receive(Stream<List<int>> data) async {
    final reader = _reader = _TransferReader(data);
    Directory? stage;
    final published = <File>[];
    final createdDirectories = <Directory>[];
    var committed = false;
    var stagedBytes = 0;
    try {
      _requireOpen();
      _progress.emit(
        const LibraryTransferProgress(
          phase: LibraryTransferPhase.receivingManifest,
        ),
        force: true,
      );
      final manifest = await reader.readManifest();
      _requireOpen();
      // Overlap hashing existing, size-matched originals with the download.
      // The future is awaited before publication; don't surface errors twice.
      final checked = <String, _CheckedTransferPath>{};
      final matching = _findExactMatches(
        manifest.media,
        checked,
        reportProgress: false,
      );
      matching.ignore();
      stage = await _parent.createTemp('.sone-transfer-');
      final media = <String, File>{};
      final artwork = <String, File>{};
      final signatures = <String, String>{};
      final labels = _blobLabelMaps(manifest);
      final staged = await _readBlobs(
        reader: reader,
        stage: stage,
        mediaBlobs: manifest.media,
        artworkBlobs: manifest.artwork,
        mediaLabels: labels.media,
        artworkLabels: labels.artwork,
        media: media,
        artwork: artwork,
        signatures: signatures,
        stagedBytes: stagedBytes,
      );
      stagedBytes = staged.stagedBytes;
      await reader.expectEnd();
      _requireOpen();

      await matching;
      _requireOpen();
      await _library._activeScan?.catchError((Object _) {});
      _requireOpen();
      _progress.emit(
        const LibraryTransferProgress(phase: LibraryTransferPhase.committing),
        force: true,
      );
      _publishing = Completer<void>();
      _library._generation++;
      final candidates = await _findExactMatches(
        manifest.media,
        checked,
        reportProgress: false,
      );
      _requireOpen();
      final neededAudioSigs = <String>{
        for (final track in manifest.tracks)
          if (track.audioSig.isNotEmpty &&
              !(candidates[track.media]?.isNotEmpty ?? false))
            track.audioSig,
      };
      final audioSigCandidates = await _findAudioSigMatches(neededAudioSigs);
      _requireOpen();
      final assignments = _assignMatches(
        manifest,
        candidates,
        audioSigCandidates: audioSigCandidates,
      );
      final tombstonedTrackIds = <String>{
        for (final track in manifest.tracks)
          if (_isAudioSigTombstoned(signatures[track.media] ?? track.audioSig))
            track.id,
      };
      final result = await _stageAndPublish(
        manifest: manifest,
        assignments: assignments,
        stage: stage,
        media: media,
        artwork: artwork,
        signatures: signatures,
        published: published,
        createdDirectories: createdDirectories,
        stagedBytes: stagedBytes,
        startIndex: staged.nextIndex,
        transferredFiles: manifest.media.length + manifest.artwork.length,
        skippedFiles: 0,
        transferredBytes: staged.transferredBytes,
        skipTrackIds: tombstonedTrackIds,
      );
      committed = true;
      return result;
    } finally {
      _finishReceive(
        committed: committed,
        published: published,
        createdDirectories: createdDirectories,
        stage: stage,
      );
      await reader.cancel();
      _reader = null;
    }
  }

  Future<_TransferResult> receiveDelta(
    Stream<List<int>> head,
    Future<Stream<List<int>>> Function(
      Future<List<int>> Function() buildRequest,
    )
    requestBlobs,
  ) async {
    final headReader = _reader = _TransferReader(head);
    _TransferReader? blobReader;
    Directory? stage;
    final published = <File>[];
    final createdDirectories = <Directory>[];
    var committed = false;
    var stagedBytes = 0;
    try {
      _requireOpen();
      _progress.emit(
        const LibraryTransferProgress(
          phase: LibraryTransferPhase.receivingManifest,
        ),
        force: true,
      );
      final manifest = await headReader.readManifest();
      await headReader.expectEnd();
      await headReader.cancel();
      _reader = null;
      _requireOpen();

      final checked = <String, _CheckedTransferPath>{};
      late Map<String, List<_TransferCandidate>> candidates;
      late Map<String, _TransferAssignment> assignments;
      final reusedArtwork = <String, _ReusedArtwork>{};
      final localArtworkSources = <String, _ReusedArtwork>{};
      late List<int> missingMediaIndices;
      late List<int> missingArtworkIndices;

      final blobs = await requestBlobs(() async {
        _requireOpen();
        await _library._activeScan?.catchError((Object _) {});
        _requireOpen();
        candidates = await _findExactMatches(
          manifest.media,
          checked,
          reportProgress: true,
        );
        _requireOpen();
        final neededAudioSigs = <String>{
          for (final track in manifest.tracks)
            if (track.audioSig.isNotEmpty &&
                !(candidates[track.media]?.isNotEmpty ?? false))
              track.audioSig,
        };
        final audioSigCandidates = await _findAudioSigMatches(neededAudioSigs);
        _requireOpen();
        assignments = _assignMatches(
          manifest,
          candidates,
          audioSigCandidates: audioSigCandidates,
        );
        final manifestTombstonedIds = <String>{
          for (final track in manifest.tracks)
            if (_isAudioSigTombstoned(track.audioSig)) track.id,
        };

        final neededMediaHashes = <String>{
          for (final track in manifest.tracks)
            if (!manifestTombstonedIds.contains(track.id))
              if (assignments[track.id] case final assignment?)
                if (assignment.existing == null &&
                    !(candidates[assignment.track.media]?.isNotEmpty ?? false))
                  assignment.track.media,
        };
        missingMediaIndices = [
          for (var i = 0; i < manifest.media.length; i++)
            if (neededMediaHashes.contains(manifest.media[i].hash)) i,
        ];

        final neededArtworkHashes = <String>{};
        final visited = <String>{};
        for (final track in manifest.tracks) {
          if (manifestTombstonedIds.contains(track.id)) continue;
          final assignment = assignments[track.id]!;
          if (!visited.add(assignment.id)) continue;
          final cover = assignment.track.override?.art;
          if (cover == null) continue;
          final match = assignment.existing;
          if (match != null) {
            final existing = await _reuseExistingArtwork(match.path, cover);
            if (existing != null) {
              reusedArtwork[assignment.id] = existing;
              continue;
            }
          }
          neededArtworkHashes.add(cover);
        }
        if (neededArtworkHashes.isNotEmpty) {
          final artworkSizes = {
            for (final blob in manifest.artwork)
              if (neededArtworkHashes.contains(blob.hash)) blob.size,
          };
          localArtworkSources.addAll(
            await _findExistingArtworkByHash(
              neededArtworkHashes,
              allowedSizes: artworkSizes,
            ),
          );
          neededArtworkHashes.removeAll(localArtworkSources.keys);
        }
        missingArtworkIndices = [
          for (var i = 0; i < manifest.artwork.length; i++)
            if (neededArtworkHashes.contains(manifest.artwork[i].hash)) i,
        ];

        return _encodeBlobSelection(
          media: missingMediaIndices,
          artwork: missingArtworkIndices,
        );
      });

      _requireOpen();
      blobReader = _reader = _TransferReader(blobs);
      stage = await _parent.createTemp('.sone-transfer-');
      final media = <String, File>{};
      final artwork = <String, File>{};
      final signatures = <String, String>{};
      final missingMediaBlobs = [
        for (final i in missingMediaIndices) manifest.media[i],
      ];
      final missingArtworkBlobs = [
        for (final i in missingArtworkIndices) manifest.artwork[i],
      ];
      final labels = _blobLabelMaps(manifest);
      final staged = await _readBlobs(
        reader: blobReader,
        stage: stage,
        mediaBlobs: missingMediaBlobs,
        artworkBlobs: missingArtworkBlobs,
        mediaLabels: labels.media,
        artworkLabels: labels.artwork,
        media: media,
        artwork: artwork,
        signatures: signatures,
        stagedBytes: stagedBytes,
      );
      stagedBytes = staged.stagedBytes;
      await blobReader.expectEnd();
      _requireOpen();

      _progress.emit(
        const LibraryTransferProgress(phase: LibraryTransferPhase.committing),
        force: true,
      );

      // Re-check local matches right before publication in case local files
      // changed while missing blobs were transferred, keeping existing
      // assignments when files are unchanged.
      _publishing = Completer<void>();
      _library._generation++;
      final cachedSignatures = _existingAudioSignatures();
      final tombstonedTrackIds = <String>{
        for (final track in manifest.tracks)
          if (_isAudioSigTombstoned(signatures[track.media] ?? track.audioSig))
            track.id,
      };
      var nextStageIndex = staged.nextIndex;
      for (final track in manifest.tracks) {
        if (tombstonedTrackIds.contains(track.id)) continue;
        final assignment = assignments[track.id]!;
        final existing = assignment.existing;
        final hash = assignment.track.media;
        if (existing != null) {
          if (!signatures.containsKey(hash)) {
            final cached = cachedSignatures[existing.path];
            signatures[hash] = cached != null && cached.isNotEmpty
                ? cached
                : await computeAudioContentSignature(existing.path);
          }
          if (_isAudioSigTombstoned(signatures[hash] ?? '')) {
            tombstonedTrackIds.add(track.id);
          }
          continue;
        }
        if (!media.containsKey(hash)) {
          final localSource = candidates[hash]?.firstOrNull;
          if (localSource == null ||
              !_matchesTransferStat(localSource.path, localSource.stat)) {
            throw StateError(
              'A matching local track changed during the transfer.',
            );
          }
          stagedBytes += localSource.stat.size;
          if (stagedBytes > _maxTransferBytes) _invalidArchive();
          media[hash] = await File(
            localSource.path,
          ).copy(_join(stage.path, 'local-${nextStageIndex++}'));
          if (!signatures.containsKey(hash)) {
            final cached = cachedSignatures[localSource.path];
            signatures[hash] = cached != null && cached.isNotEmpty
                ? cached
                : await computeAudioContentSignature(localSource.path);
          }
          if (_isAudioSigTombstoned(signatures[hash] ?? '')) {
            tombstonedTrackIds.add(track.id);
          }
        }
      }
      for (final entry in localArtworkSources.entries) {
        final hash = entry.key;
        if (artwork.containsKey(hash)) continue;
        final source = entry.value;
        if (!_matchesTransferStat(source.path, source.stat)) {
          throw StateError(
            'Matching custom artwork changed during the transfer.',
          );
        }
        stagedBytes += source.stat.size;
        if (stagedBytes > _maxTransferBytes) _invalidArchive();
        artwork[hash] = await File(
          source.path,
        ).copy(_join(stage.path, 'art-local-${nextStageIndex++}'));
      }

      final transferredFiles =
          missingMediaIndices.length + missingArtworkIndices.length;
      final skippedFiles =
          (manifest.media.length - missingMediaIndices.length) +
          (manifest.artwork.length - missingArtworkIndices.length);
      final result = await _stageAndPublish(
        manifest: manifest,
        assignments: assignments,
        stage: stage,
        media: media,
        artwork: artwork,
        signatures: signatures,
        published: published,
        createdDirectories: createdDirectories,
        stagedBytes: stagedBytes,
        startIndex: nextStageIndex,
        precheckedArt: reusedArtwork,
        transferredFiles: transferredFiles,
        skippedFiles: skippedFiles,
        transferredBytes: staged.transferredBytes,
        skipTrackIds: tombstonedTrackIds,
      );
      committed = true;
      return result;
    } finally {
      _finishReceive(
        committed: committed,
        published: published,
        createdDirectories: createdDirectories,
        stage: stage,
      );
      await headReader.cancel();
      await blobReader?.cancel();
      _reader = null;
    }
  }

  ({Map<String, String> media, Map<String, String> artwork}) _blobLabelMaps(
    _TransferManifest manifest,
  ) {
    final media = <String, String>{};
    final artwork = <String, String>{};
    for (final track in manifest.tracks) {
      final title = (track.override?.title ?? track.title).trim();
      final artist = (track.override?.artist ?? track.artist).trim();
      final displayTitle = title.isEmpty ? 'track${track.extension}' : title;
      media.putIfAbsent(
        track.media,
        () => artist.isEmpty ? displayTitle : '$artist — $displayTitle',
      );
      final art = track.override?.art;
      if (art != null) {
        artwork.putIfAbsent(art, () => displayTitle);
      }
    }
    return (media: media, artwork: artwork);
  }

  Future<({int stagedBytes, int nextIndex, int transferredBytes})> _readBlobs({
    required _TransferReader reader,
    required Directory stage,
    required List<_TransferBlob> mediaBlobs,
    required List<_TransferBlob> artworkBlobs,
    required Map<String, String> mediaLabels,
    required Map<String, String> artworkLabels,
    required Map<String, File> media,
    required Map<String, File> artwork,
    required Map<String, String> signatures,
    required int stagedBytes,
  }) async {
    final totalFiles = mediaBlobs.length + artworkBlobs.length;
    var totalBytes = 0;
    for (final blob in mediaBlobs) {
      totalBytes += blob.size;
    }
    for (final blob in artworkBlobs) {
      totalBytes += blob.size;
    }
    var completedFiles = 0;
    var transferredBytes = 0;
    if (totalFiles == 0) {
      _progress.emit(
        const LibraryTransferProgress(
          phase: LibraryTransferPhase.transferring,
          completedItems: 0,
          totalItems: 0,
          transferredBytes: 0,
          totalBytes: 0,
        ),
        force: true,
      );
    }
    var index = 0;
    for (final blob in mediaBlobs) {
      _requireOpen();
      stagedBytes += blob.size;
      if (stagedBytes > _maxTransferBytes) _invalidArchive();
      final label = mediaLabels[blob.hash];
      _progress.emit(
        LibraryTransferProgress(
          phase: LibraryTransferPhase.transferring,
          completedItems: completedFiles,
          totalItems: totalFiles,
          transferredBytes: transferredBytes,
          totalBytes: totalBytes,
          currentItem: label,
        ),
        force: true,
      );
      final file = File(_join(stage.path, 'media-${index++}'));
      await reader.readBlob(
        file,
        blob,
        checkCancelled: _requireOpen,
        onBytes: (count) {
          transferredBytes += count;
          _progress.emit(
            LibraryTransferProgress(
              phase: LibraryTransferPhase.transferring,
              completedItems: completedFiles,
              totalItems: totalFiles,
              transferredBytes: transferredBytes,
              totalBytes: totalBytes,
              currentItem: label,
            ),
          );
        },
      );
      completedFiles++;
      _progress.emit(
        LibraryTransferProgress(
          phase: LibraryTransferPhase.transferring,
          completedItems: completedFiles,
          totalItems: totalFiles,
          transferredBytes: transferredBytes,
          totalBytes: totalBytes,
          currentItem: label,
        ),
        force: true,
      );
      signatures[blob.hash] = await computeAudioContentSignature(file.path);
      media[blob.hash] = file;
    }
    for (final blob in artworkBlobs) {
      _requireOpen();
      stagedBytes += blob.size;
      if (stagedBytes > _maxTransferBytes) _invalidArchive();
      final label = artworkLabels[blob.hash];
      _progress.emit(
        LibraryTransferProgress(
          phase: LibraryTransferPhase.transferring,
          completedItems: completedFiles,
          totalItems: totalFiles,
          transferredBytes: transferredBytes,
          totalBytes: totalBytes,
          currentItem: label,
        ),
        force: true,
      );
      final file = File(_join(stage.path, 'art-${index++}'));
      await reader.readBlob(
        file,
        blob,
        checkCancelled: _requireOpen,
        onBytes: (count) {
          transferredBytes += count;
          _progress.emit(
            LibraryTransferProgress(
              phase: LibraryTransferPhase.transferring,
              completedItems: completedFiles,
              totalItems: totalFiles,
              transferredBytes: transferredBytes,
              totalBytes: totalBytes,
              currentItem: label,
            ),
          );
        },
      );
      completedFiles++;
      _progress.emit(
        LibraryTransferProgress(
          phase: LibraryTransferPhase.transferring,
          completedItems: completedFiles,
          totalItems: totalFiles,
          transferredBytes: transferredBytes,
          totalBytes: totalBytes,
          currentItem: label,
        ),
        force: true,
      );
      if (!await _validTransferArtwork(file)) {
        throw const FormatException(
          'Invalid custom artwork in library transfer.',
        );
      }
      artwork[blob.hash] = file;
    }
    return (
      stagedBytes: stagedBytes,
      nextIndex: index,
      transferredBytes: transferredBytes,
    );
  }

  Future<_ReusedArtwork?> _reuseExistingArtwork(
    String trackPath,
    String expectedHash,
  ) async {
    final currentPath = _library._trackOverrides[trackPath]?.artworkPath;
    if (currentPath == null || currentPath.isEmpty) return null;
    final current = await _hashTransferFile(
      File(currentPath),
      maxSize: _maxArtworkBytes,
      strict: false,
      checkCancelled: _requireOpen,
    );
    if (current?.blob.hash != expectedHash) return null;
    return (path: currentPath, stat: current!.stat);
  }

  Future<Map<String, _ReusedArtwork>> _findExistingArtworkByHash(
    Set<String> neededHashes, {
    required Set<int> allowedSizes,
  }) async {
    if (neededHashes.isEmpty || allowedSizes.isEmpty) return const {};
    final found = <String, _ReusedArtwork>{};
    final checkedPaths = <String>{};
    for (final override in _library._trackOverrides.values) {
      _requireOpen();
      final artPath = override.artworkPath;
      if (artPath.isEmpty || !checkedPaths.add(artPath)) continue;
      final hashed = await _hashTransferFile(
        File(artPath),
        maxSize: _maxArtworkBytes,
        allowedSizes: allowedSizes,
        strict: false,
        checkCancelled: _requireOpen,
      );
      if (hashed == null) continue;
      final hash = hashed.blob.hash;
      if (neededHashes.contains(hash) && !found.containsKey(hash)) {
        found[hash] = (path: artPath, stat: hashed.stat);
        if (found.length == neededHashes.length) break;
      }
    }
    return found;
  }

  Map<String, String> _existingAudioSignatures() => {
    for (final row in _db.select('SELECT path, audio_sig FROM local_track'))
      row['path'] as String: row['audio_sig'] as String,
  };

  Future<_TransferResult> _stageAndPublish({
    required _TransferManifest manifest,
    required Map<String, _TransferAssignment> assignments,
    required Directory stage,
    required Map<String, File> media,
    required Map<String, File> artwork,
    required Map<String, String> signatures,
    required List<File> published,
    required List<Directory> createdDirectories,
    required int stagedBytes,
    required int startIndex,
    required int transferredFiles,
    required int skippedFiles,
    required int transferredBytes,
    Map<String, _ReusedArtwork> precheckedArt = const {},
    Set<String> skipTrackIds = const {},
  }) async {
    var index = startIndex;
    final targets = <String, _TransferTarget>{};
    final nonce = _folderBasename(stage.path).substring(1);
    final claimedStageFiles = <String>{};
    final plannedTransferNames = <String>{};
    String allocateTransferPath(_TransferTrack track) {
      final displayTitle = (track.override?.title ?? track.title).trim();
      final displayArtist = (track.override?.artist ?? track.artist).trim();
      final baseName = buildReadableAudioFileName(
        extension: track.extension,
        title: displayTitle,
        artist: displayArtist,
      );
      final dot = baseName.lastIndexOf('.');
      final stem = dot > 0 ? baseName.substring(0, dot) : baseName;
      final ext = dot > 0 ? baseName.substring(dot) : '';
      final dirPath = _library._transferredMusicDir.path;
      for (var attempt = 1; attempt < 10000; attempt++) {
        final candidate = attempt == 1 ? baseName : '$stem ($attempt)$ext';
        final lower = candidate.toLowerCase();
        if (plannedTransferNames.contains(lower)) continue;
        final fullPath = _join(dirPath, candidate);
        if (FileSystemEntity.typeSync(fullPath, followLinks: false) ==
            FileSystemEntityType.notFound) {
          plannedTransferNames.add(lower);
          return fullPath;
        }
      }
      final fallback = '$stem-$nonce-${index++}$ext';
      plannedTransferNames.add(fallback.toLowerCase());
      return _join(dirPath, fallback);
    }

    Future<File> claim(File file) async {
      if (claimedStageFiles.add(file.path)) return file;
      stagedBytes += await file.length();
      if (stagedBytes > _maxTransferBytes) _invalidArchive();
      return file.copy(_join(stage.path, 'copy-${index++}'));
    }

    for (final track in manifest.tracks) {
      _requireOpen();
      if (skipTrackIds.contains(track.id)) continue;
      final assignment = assignments[track.id]!;
      if (targets.containsKey(assignment.id)) continue;
      final representative = assignment.track;
      final match = assignment.existing;
      final path = match?.path ?? allocateTransferPath(representative);
      final cover = representative.override?.art;
      final String artworkPath;
      File? stagedArt;
      FileStat? reusedArtwork;
      if (cover == null) {
        artworkPath = '';
      } else {
        final existingArt =
            precheckedArt[assignment.id] ??
            await _reuseExistingArtwork(path, cover);
        if (existingArt != null) {
          // Revalidate the existing cover at publication below if reused.
          artworkPath = existingArt.path;
          reusedArtwork = existingArt.stat;
        } else {
          stagedArt = await claim(artwork[cover]!);
          artworkPath = _join(
            _library._customArtworkDir.absolute.path,
            'transfer-$nonce-${index++}.img',
          );
        }
      }
      final stagedMedia = match == null
          ? await claim(media[track.media]!)
          : null;
      final meta = preserveSyncState && match != null
          ? null
          : await _library._readMetadata(
              (stagedMedia ?? File(match!.path)).path,
            );
      _requireOpen();
      targets[assignment.id] = (
        track: representative,
        existing: match,
        matchedByAudioSig: assignment.matchedByAudioSig,
        stagedMedia: stagedMedia,
        path: path,
        stagedArt: stagedArt,
        reusedArtwork: reusedArtwork,
        artworkPath: artworkPath,
        albumArtist: meta?.albumArtist ?? '',
        artistsJson: meta == null
            ? ''
            : LocalLibraryController._encodeArtistsJson(meta.artists),
      );
    }
    _requireOpen();
    for (final target in targets.values) {
      final existing = target.existing;
      if (existing != null &&
          !_matchesTransferStat(existing.path, existing.stat)) {
        throw StateError('A matching local track changed during the transfer.');
      }
      if (target.stagedArt == null &&
          target.artworkPath.isNotEmpty &&
          (_library._trackOverrides[target.path]?.artworkPath !=
                  target.artworkPath ||
              !_matchesTransferStat(
                target.artworkPath,
                target.reusedArtwork!,
              ))) {
        throw StateError(
          'Matching custom artwork changed during the transfer.',
        );
      }
      if (target.stagedMedia != null) {
        _placeFile(
          target.stagedMedia!,
          target.path,
          published,
          createdDirectories,
        );
      }
      if (target.stagedArt != null) {
        _placeFile(
          target.stagedArt!,
          target.artworkPath,
          published,
          createdDirectories,
        );
      }
    }
    final paths = {
      for (final track in manifest.tracks)
        if (!skipTrackIds.contains(track.id))
          track.id: targets[assignments[track.id]!.id]!.path,
    };
    final oldArt = <String>{};
    final result = _publish(
      manifest,
      targets.values,
      signatures,
      paths,
      oldArt,
      transferredFiles: transferredFiles,
      skippedFiles: skippedFiles,
      transferredBytes: transferredBytes,
    );
    _library._deleteUnusedCovers(oldArt);
    _library._refreshAfterTransfer(
      artworkChanged: result.touchedTracks.isNotEmpty,
    );
    return result;
  }

  void _finishReceive({
    required bool committed,
    required List<File> published,
    required List<Directory> createdDirectories,
    required Directory? stage,
  }) {
    _cancelled = true;
    _publishing?.complete();
    _publishing = null;
    if (!committed) {
      for (final file in published) {
        LocalLibraryController._deleteFileQuietly(file.path);
      }
      for (final directory in createdDirectories) {
        try {
          directory.deleteSync();
        } on FileSystemException {
          // Don't remove unrelated files or mask the transfer error.
        }
      }
    }
    if (stage != null) {
      try {
        stage.deleteSync(recursive: true);
      } on FileSystemException {
        // Staging is never scanned or published; don't mask the transfer result.
      }
    }
  }

  Future<Map<String, List<_TransferCandidate>>> _findExactMatches(
    List<_TransferBlob> media,
    Map<String, _CheckedTransferPath> checked, {
    bool reportProgress = true,
  }) async {
    final hashes = {for (final blob in media) blob.hash};
    final sizes = {for (final blob in media) blob.size};
    final matches = <String, List<_TransferCandidate>>{};
    if (sizes.isEmpty) return matches;
    final paths = _db.select(
      'SELECT path, size, mtime_ms FROM local_track ORDER BY path',
    );
    if (reportProgress) {
      _progress.emit(
        LibraryTransferProgress(
          phase: LibraryTransferPhase.matching,
          completedItems: 0,
          totalItems: paths.length,
        ),
        force: true,
      );
    }
    final visible = {for (final track in _library.tracks) track.localPath};
    var checkedCount = 0;
    for (final row in paths) {
      _requireOpen();
      checkedCount++;
      final path = row['path'] as String;
      if (reportProgress) {
        _progress.emit(
          LibraryTransferProgress(
            phase: LibraryTransferPhase.matching,
            completedItems: checkedCount - 1,
            totalItems: paths.length,
            currentItem: _folderBasename(path),
          ),
        );
      }
      final catalog = (row['size'] as int, row['mtime_ms'] as int);
      final previous = checked[path];
      final hashed = previous?.catalog == catalog
          ? previous!.file
          : await _hashTransferFile(
              File(path),
              maxSize: _maxMediaBytes,
              allowedSizes: sizes,
              strict: false,
              checkCancelled: _requireOpen,
            );
      checked[path] = (catalog: catalog, file: hashed);
      if (hashed == null || !hashes.contains(hashed.blob.hash)) continue;
      (matches[hashed.blob.hash] ??= []).add((path: path, stat: hashed.stat));
    }
    if (reportProgress) {
      _progress.emit(
        LibraryTransferProgress(
          phase: LibraryTransferPhase.matching,
          completedItems: paths.length,
          totalItems: paths.length,
        ),
        force: true,
      );
    }
    for (final candidates in matches.values) {
      // Prefer the receiver's visible copy, then a deterministic path order.
      candidates.sort((a, b) {
        final visibility =
            (visible.contains(b.path) ? 1 : 0) -
            (visible.contains(a.path) ? 1 : 0);
        return visibility == 0 ? a.path.compareTo(b.path) : visibility;
      });
    }
    return matches;
  }

  Future<Map<String, List<_TransferCandidate>>> _findAudioSigMatches(
    Set<String> neededAudioSigs,
  ) async {
    final matches = <String, List<_TransferCandidate>>{};
    if (neededAudioSigs.isEmpty) return matches;
    final rows = _db.select(
      'SELECT path, size, mtime_ms, audio_sig FROM local_track ORDER BY path',
    );
    final visible = {for (final track in _library.tracks) track.localPath};
    for (final row in rows) {
      _requireOpen();
      final path = row['path'] as String;
      if (FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.file) {
        continue;
      }
      final FileStat stat;
      try {
        stat = File(path).statSync();
      } on FileSystemException {
        continue;
      }
      if (stat.type != FileSystemEntityType.file || stat.size < 256) continue;
      final cachedSig = row['audio_sig'] as String;
      final unchanged =
          row['size'] == stat.size &&
          row['mtime_ms'] == stat.modified.millisecondsSinceEpoch;
      final audioSig = unchanged && cachedSig.isNotEmpty
          ? cachedSig
          : await computeAudioContentSignature(path);
      if (audioSig.isEmpty || !neededAudioSigs.contains(audioSig)) continue;
      (matches[audioSig] ??= []).add((path: path, stat: stat));
    }
    for (final candidates in matches.values) {
      candidates.sort((a, b) {
        final visibility =
            (visible.contains(b.path) ? 1 : 0) -
            (visible.contains(a.path) ? 1 : 0);
        return visibility == 0 ? a.path.compareTo(b.path) : visibility;
      });
    }
    return matches;
  }

  Map<String, _TransferAssignment> _assignMatches(
    _TransferManifest manifest,
    Map<String, List<_TransferCandidate>> candidates, {
    Map<String, List<_TransferCandidate>> audioSigCandidates = const {},
  }) {
    final priorPaths = {
      for (final row in _db.select(
        '''
        SELECT track_id, path FROM local_transfer_track WHERE device = ?
      ''',
        [manifest.device],
      ))
        row['track_id'] as String: row['path'] as String,
    };
    final exactPaths = <String, _TransferCandidate>{
      for (final group in candidates.values)
        for (final candidate in group) candidate.path: candidate,
    };
    final hashByPath = {
      for (final entry in candidates.entries)
        for (final candidate in entry.value) candidate.path: entry.key,
    };
    final sigByPath = {
      for (final entry in audioSigCandidates.entries)
        for (final candidate in entry.value) candidate.path: entry.key,
    };
    final sigCandidateByPath = <String, _TransferCandidate>{
      for (final group in audioSigCandidates.values)
        for (final candidate in group) candidate.path: candidate,
    };
    final claimed = <String>{};
    final assignments = <String, _TransferAssignment>{};
    final equivalent = <Object, _TransferAssignment>{};
    final cursor = <String, int>{};
    Object values(_TransferTrack track) => (
      track.media,
      track.title,
      track.artist,
      track.album,
      track.durationUs,
      track.override,
      track.decision,
    );

    // First reserve exact matches associated with this sender in previous
    // transfers. A sender path whose bytes changed is a distinct file version.
    final reserved = <String, _TransferAssignment>{};
    for (final track in manifest.tracks) {
      final path = priorPaths[track.id];
      if (path == null || hashByPath[path] != track.media) continue;
      final previous = reserved[path];
      if (previous != null) {
        if (values(previous.track) == values(track)) {
          assignments[track.id] = previous;
        }
        continue;
      }
      claimed.add(path);
      final assignment = _TransferAssignment(track.id, track, exactPaths[path]);
      reserved[path] = assignment;
      assignments[track.id] = assignment;
      equivalent.putIfAbsent(values(track), () => assignment);
    }
    for (final track in manifest.tracks) {
      if (assignments.containsKey(track.id)) continue;
      final options = candidates[track.media] ?? const <_TransferCandidate>[];
      var next = cursor[track.media] ?? 0;
      while (next < options.length && claimed.contains(options[next].path)) {
        next++;
      }
      final key = values(track);
      if (next < options.length) {
        final option = options[next];
        claimed.add(option.path);
        cursor[track.media] = next + 1;
        final assignment = _TransferAssignment(track.id, track, option);
        assignments[track.id] = assignment;
        equivalent.putIfAbsent(key, () => assignment);
      } else if (options.isEmpty && track.audioSig.isNotEmpty) {
        final sigOptions =
            audioSigCandidates[track.audioSig] ?? const <_TransferCandidate>[];
        final priorPath = priorPaths[track.id];
        _TransferCandidate? sigOption;
        if (priorPath != null &&
            sigByPath[priorPath] == track.audioSig &&
            !claimed.contains(priorPath)) {
          sigOption = sigCandidateByPath[priorPath];
        } else {
          for (final candidate in sigOptions) {
            if (!claimed.contains(candidate.path)) {
              sigOption = candidate;
              break;
            }
          }
        }
        if (sigOption != null) {
          claimed.add(sigOption.path);
          final assignment = _TransferAssignment(
            track.id,
            track,
            sigOption,
            matchedByAudioSig: true,
          );
          assignments[track.id] = assignment;
          equivalent.putIfAbsent(key, () => assignment);
        } else {
          cursor[track.media] = next;
          assignments[track.id] = equivalent.putIfAbsent(
            key,
            () => _TransferAssignment(track.id, track, null),
          );
        }
      } else {
        cursor[track.media] = next;
        // Collapse copies with identical library data, but retain distinct
        // edits or duplicate visibility rules on otherwise identical media.
        assignments[track.id] = equivalent.putIfAbsent(
          key,
          () => _TransferAssignment(track.id, track, null),
        );
      }
    }
    return assignments;
  }

  _TransferResult _publish(
    _TransferManifest manifest,
    Iterable<_TransferTarget> targets,
    Map<String, String> signatures,
    Map<String, String> paths,
    Set<String> oldArt, {
    required int transferredFiles,
    required int skippedFiles,
    required int transferredBytes,
  }) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final touched = paths.values.toSet();
    final favorites = {for (final id in manifest.favorites) ?paths[id]};
    final queue = [for (final id in manifest.queue) ?paths[id]];
    final managedPath = _library._transferredMusicDir.path;
    var addedTracks = 0;
    var updatedTracks = 0;
    final changes = <LibraryTransferChange>[];
    _db.execute('BEGIN IMMEDIATE');
    try {
      if (targets.any((target) => target.stagedMedia != null)) {
        _db.execute(
          'INSERT OR IGNORE INTO local_folder (path, label, added_at) VALUES (?, ?, ?)',
          [managedPath, _transferFolderLabel, now],
        );
      }
      for (final target in targets) {
        final path = target.path;
        final track = target.track;
        final existing = target.existing;
        var folder = managedPath;
        var trackChanged = false;
        var nextOverride = track.override;
        // Check the winner at commit, not when selecting blobs: a local edit
        // or a newer remote operation may have arrived during the transfer.
        final expectedArt = preserveSyncState
            ? _library._coverHash(signatures[track.media] ?? track.audioSig)
            : null;
        final incomingArt = track.override?.art;
        final rejectedArt = expectedArt != null && incomingArt != expectedArt;
        final artPath = rejectedArt ? '' : target.artworkPath;
        var replaceCover = false;
        String? syncDisplayTitle;
        String? syncDisplayArtist;
        var effectiveTitle = track.title;
        var effectiveArtist = track.artist;
        var effectiveAlbum = track.album;
        var effectiveAlbumArtist = target.albumArtist;
        var effectiveArtistsJson = target.artistsJson;
        var effectiveDurationUs = track.durationUs;
        if (existing != null) {
          final rows = _db.select(
            '''
            SELECT t.folder_path, t.size, t.mtime_ms, t.title, t.artist, t.album,
              t.album_artist, t.artists_json, t.duration_us,
              o.title AS override_title, o.artist AS override_artist, o.artwork_path,
              d.decision, m.path IS NOT NULL AS is_managed,
              EXISTS(SELECT 1 FROM local_favorite f WHERE f.path = t.path) AS is_fav
            FROM local_track t
            LEFT JOIN local_track_override o ON t.path = o.path
            LEFT JOIN local_duplicate_decision d ON t.path = d.path
            LEFT JOIN local_transfer_media m ON t.path = m.path
            WHERE t.path = ?
            ''',
            [path],
          );
          if (rows.isEmpty) {
            throw StateError(
              'A matching local track was removed during the transfer.',
            );
          }
          final prev = rows.single;
          folder = prev['folder_path'] as String;
          if (prev['size'] != existing.stat.size ||
              prev['mtime_ms'] !=
                  existing.stat.modified.millisecondsSinceEpoch) {
            _db.execute('DELETE FROM local_embedded_art WHERE path = ?', [
              path,
            ]);
          }
          final prevTitle = prev['title'] as String;
          final prevArtist = prev['artist'] as String;
          final prevAlbum = prev['album'] as String;
          final prevDurationUs = prev['duration_us'] as int;
          if (target.matchedByAudioSig &&
              track.override == null &&
              prevTitle.isNotEmpty) {
            effectiveTitle = prevTitle;
            effectiveArtist = prevArtist;
            effectiveAlbum = prevAlbum;
            effectiveDurationUs = prevDurationUs;
          }
          final prevOverrideTitle = prev['override_title'] as String?;
          final prevOverrideArtist = prev['override_artist'] as String?;
          final prevArt = (prev['artwork_path'] as String?) ?? '';
          final prevDecision = prev['decision'] as String?;
          final prevFav = (prev['is_fav'] as int) != 0;
          if (preserveSyncState) {
            // Stale live snapshots do not overwrite local edits. The one
            // exception is the generated filename previously stored as tags
            // for a registered legacy transfer.
            effectiveTitle = prevTitle;
            effectiveArtist = prevArtist;
            effectiveAlbum = prevAlbum;
            effectiveAlbumArtist = prev['album_artist'] as String;
            effectiveArtistsJson = prev['artists_json'] as String;
            effectiveDurationUs = prevDurationUs;
            // Unversioned snapshots can only fill a gap. A versioned
            // replacement must match the winning content hash.
            replaceCover =
                artPath.isNotEmpty &&
                (prevArt.isEmpty || expectedArt != null) &&
                prevArt != artPath;
            trackChanged = replaceCover;
            if (prev['is_managed'] == 1 && prevOverrideTitle == null) {
              final incomingTitle =
                  nextOverride != null &&
                      _usableTransferTitle(nextOverride.title)
                  ? nextOverride.title
                  : track.title;
              final incomingArtist =
                  nextOverride != null &&
                      _usableTransferTitle(nextOverride.title)
                  ? nextOverride.artist
                  : track.artist;
              final needsLegacy = _needsTransferMetadata(
                path,
                prevTitle,
                prevArtist,
              );
              final needsArtistRepair =
                  prevArtist.trim().isEmpty && incomingArtist.trim().isNotEmpty;
              if ((needsLegacy || needsArtistRepair) &&
                  _usableTransferTitle(incomingTitle)) {
                effectiveTitle = incomingTitle;
                effectiveArtist = incomingArtist;
                trackChanged = true;
              }
            }
            syncDisplayTitle = prevOverrideTitle;
            syncDisplayArtist = prevOverrideArtist;
          } else {
            final incomingOverrideTitle = nextOverride?.title;
            final incomingTitle =
                incomingOverrideTitle != null &&
                    incomingOverrideTitle.isNotEmpty
                ? incomingOverrideTitle
                : track.title;
            final previousTitle =
                prevOverrideTitle != null && prevOverrideTitle.isNotEmpty
                ? prevOverrideTitle
                : prevTitle;
            if (_isTransferPlaceholder(incomingTitle.trim()) &&
                _usableTransferTitle(previousTitle)) {
              // Keep good local text when an explicit snapshot only offers a
              // legacy filename. Apply its other changes as usual.
              effectiveTitle = prevTitle;
              effectiveArtist = prevArtist;
              effectiveAlbum = prevAlbum;
              effectiveAlbumArtist = prev['album_artist'] as String;
              effectiveArtistsJson = prev['artists_json'] as String;
              effectiveDurationUs = prevDurationUs;
              if (nextOverride != null || prevOverrideTitle != null) {
                nextOverride = (
                  title: prevOverrideTitle ?? prevTitle,
                  artist: prevOverrideArtist ?? prevArtist,
                  art: nextOverride?.art,
                );
              }
            }
            trackChanged =
                prevTitle != effectiveTitle ||
                prevArtist != effectiveArtist ||
                prevAlbum != effectiveAlbum ||
                prevOverrideTitle != nextOverride?.title ||
                prevOverrideArtist != nextOverride?.artist ||
                prevArt != target.artworkPath ||
                prevDecision != track.decision ||
                prevFav != favorites.contains(path);
          }
        } else {
          _db.execute('INSERT INTO local_transfer_media (path) VALUES (?)', [
            path,
          ]);
        }
        final displayOverride = preserveSyncState && existing != null
            ? null
            : nextOverride;
        final displayTitle =
            (displayOverride?.title ?? syncDisplayTitle ?? effectiveTitle)
                .trim();
        final displayArtist =
            (displayOverride?.artist ?? syncDisplayArtist ?? effectiveArtist)
                .trim();
        final changeTitle = displayTitle.isEmpty
            ? _folderBasename(path)
            : displayTitle;
        final changeDetail = displayArtist.isEmpty ? null : displayArtist;
        if (existing == null) {
          addedTracks++;
          changes.add(
            LibraryTransferChange(
              kind: LibraryTransferChangeKind.addedTrack,
              title: changeTitle,
              detail: changeDetail,
            ),
          );
        } else if (trackChanged) {
          updatedTracks++;
          changes.add(
            LibraryTransferChange(
              kind: LibraryTransferChangeKind.updatedTrack,
              title: changeTitle,
              detail: changeDetail,
            ),
          );
        }
        final stat = existing?.stat ?? File(path).statSync();
        _db.execute(
          '''
          INSERT INTO local_track (path, folder_path, mtime_ms, size, title, artist,
            album, album_artist, artists_json, duration_us, audio_sig, duration_revision, metadata_revision)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(path) DO UPDATE SET
            mtime_ms = excluded.mtime_ms, size = excluded.size, title = excluded.title,
            artist = excluded.artist, album = excluded.album,
            album_artist = excluded.album_artist, artists_json = excluded.artists_json,
            duration_us = excluded.duration_us, audio_sig = excluded.audio_sig,
            duration_revision = excluded.duration_revision,
            metadata_revision = excluded.metadata_revision
        ''',
          [
            path,
            folder,
            stat.modified.millisecondsSinceEpoch,
            stat.size,
            effectiveTitle,
            effectiveArtist,
            effectiveAlbum,
            effectiveAlbumArtist,
            effectiveArtistsJson,
            effectiveDurationUs,
            signatures[track.media],
            LocalLibraryController._durationRevision,
            LocalLibraryController._metadataRevision,
          ],
        );
        final previousArt = _library._trackOverrides[path]?.artworkPath;
        if (preserveSyncState &&
            (rejectedArt || (existing != null && !replaceCover))) {
          if (target.stagedArt != null) oldArt.add(target.artworkPath);
        } else if (previousArt != null &&
            previousArt.isNotEmpty &&
            previousArt != artPath) {
          oldArt.add(previousArt);
        }
        if (!preserveSyncState || existing == null) {
          final override = nextOverride;
          if (override == null) {
            _db.execute('DELETE FROM local_track_override WHERE path = ?', [
              path,
            ]);
          } else {
            _db.execute(
              '''
              INSERT INTO local_track_override (path, title, artist, artwork_path, updated_at)
              VALUES (?, ?, ?, ?, ?) ON CONFLICT(path) DO UPDATE SET title = excluded.title,
                artist = excluded.artist, artwork_path = excluded.artwork_path,
                updated_at = excluded.updated_at
            ''',
              [path, override.title, override.artist, artPath, now],
            );
          }
          final decision = track.decision;
          if (decision == null) {
            _db.execute('DELETE FROM local_duplicate_decision WHERE path = ?', [
              path,
            ]);
          } else {
            _db.execute(
              '''
              INSERT INTO local_duplicate_decision (path, group_key, decision, updated_at)
              VALUES (?, ?, ?, ?) ON CONFLICT(path) DO UPDATE SET group_key = excluded.group_key,
                decision = excluded.decision, updated_at = excluded.updated_at
            ''',
              [path, 'transfer:${track.media}', decision, now],
            );
          }
          _db.execute('DELETE FROM local_removed_track WHERE path = ?', [path]);
          if (favorites.contains(path)) {
            _db.execute(
              'INSERT OR IGNORE INTO local_favorite (path) VALUES (?)',
              [path],
            );
          } else {
            _db.execute('DELETE FROM local_favorite WHERE path = ?', [path]);
          }
        } else if (replaceCover) {
          _db.execute(
            '''
            INSERT INTO local_track_override (path, title, artist, artwork_path, updated_at)
            VALUES (?, ?, ?, ?, ?) ON CONFLICT(path) DO UPDATE SET
              artwork_path = excluded.artwork_path,
              updated_at = excluded.updated_at
            ''',
            [path, effectiveTitle, effectiveArtist, artPath, now],
          );
        }
      }
      for (final entry in paths.entries) {
        _db.execute(
          '''
          INSERT INTO local_transfer_track (device, track_id, path) VALUES (?, ?, ?)
          ON CONFLICT(device, track_id) DO UPDATE SET path = excluded.path
        ''',
          [manifest.device, entry.key, entry.value],
        );
      }
      final updatedPlaylists = _restorePlaylists(
        manifest.playlists,
        paths,
        changes,
      );
      if (preserveSyncState && touched.isNotEmpty) {
        _library._reconcileSyncLwwForPaths(touched, oldArt);
      }
      _db.execute('COMMIT');
      if (preserveSyncState && touched.isNotEmpty) {
        _library._applyWinningSyncedLrcForPaths(touched);
      }
      return (
        touchedTracks: touched.toList(),
        favorites: favorites.toList(),
        queue: queue,
        queueIndex: manifest.queueIndex,
        positionMs: manifest.positionMs,
        summary: LibraryTransferSummary(
          received: true,
          totalTracks: targets.length,
          transferredFiles: transferredFiles,
          skippedFiles: skippedFiles,
          transferredBytes: transferredBytes,
          addedTracks: addedTracks,
          updatedTracks: updatedTracks,
          updatedPlaylists: updatedPlaylists,
          playlistsCount: manifest.playlists.length,
          favoritesCount: favorites.length,
          queueRestored: queue.isNotEmpty,
          changes: changes,
        ),
      );
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  int _restorePlaylists(
    List<_TransferPlaylist> playlists,
    Map<String, String> paths,
    List<LibraryTransferChange> changes,
  ) {
    if (playlists.isEmpty) return 0;
    var updatedPlaylists = 0;
    final secret = utf8.encode(_deviceSecret());
    final device = sha256.convert(secret).toString();
    final ids = Hmac(sha256, secret);
    final nativeIds = {
      for (final row in _db.select(
        '''
        SELECT p.id FROM user_playlist p
        WHERE NOT EXISTS (SELECT 1 FROM local_transfer_playlist x WHERE x.playlist_id = p.id)
      ''',
      ))
        ids.convert(utf8.encode('playlist\u0000${row['id']}')).toString():
            row['id'] as String,
    };
    for (final playlist in playlists) {
      final existing = _db.select(
        '''
        SELECT playlist_id FROM local_transfer_playlist WHERE origin_device = ? AND origin_id = ?
      ''',
        [playlist.device, playlist.id],
      );
      String? id = existing.isNotEmpty
          ? existing.single['playlist_id'] as String
          : (playlist.device == device ? nativeIds[playlist.id] : null);
      if (id == null && playlist.syncId.isNotEmpty) {
        final claimed = _db.select(
          'SELECT 1 FROM local_transfer_playlist WHERE playlist_id = ? LIMIT 1',
          [playlist.syncId],
        );
        if (claimed.isEmpty) {
          id = playlist.syncId;
        }
      }
      id ??=
          _db
                  .select(
                    "SELECT 'import_' || lower(hex(randomblob(16))) AS id",
                  )
                  .single['id']
              as String;
      if (_isPlaylistTombstoned(id)) continue;
      final prevRows = _db.select(
        'SELECT name FROM user_playlist WHERE id = ?',
        [id],
      );
      final prevTracks = [
        for (final row in _db.select(
          'SELECT track_key FROM user_playlist_track WHERE playlist_id = ? ORDER BY position, added_at',
          [id],
        ))
          row['track_key'] as String,
      ];
      final lwwPlaylist = preserveSyncState
          ? _library.syncEngine.stateFor(SyncOpKind.playlist, id)
          : null;
      final effectiveName =
          (lwwPlaylist != null &&
              lwwPlaylist.payload['name'] is String &&
              (lwwPlaylist.payload['name'] as String).trim().isNotEmpty)
          ? (lwwPlaylist.payload['name'] as String).trim()
          : (preserveSyncState && prevRows.isNotEmpty)
          ? prevRows.single['name'] as String
          : playlist.name;
      final manifestTracks = {
        for (final track in playlist.tracks) ?paths[track],
      }.toList(growable: false);
      final nextTracks = preserveSyncState && prevRows.isNotEmpty
          ? {...prevTracks, ...manifestTracks}.toList(growable: false)
          : manifestTracks;
      final playlistChanged =
          prevRows.isEmpty ||
          prevRows.single['name'] != effectiveName ||
          !listEquals(prevTracks, nextTracks);
      _db.execute(
        '''
        INSERT INTO user_playlist (id, name, created_at, updated_at) VALUES (?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET name = excluded.name, created_at = excluded.created_at,
          updated_at = excluded.updated_at
      ''',
        [id, effectiveName, playlist.createdAt, playlist.updatedAt],
      );
      if (existing.isEmpty) {
        _db.execute(
          '''
          INSERT INTO local_transfer_playlist (playlist_id, origin_device, origin_id) VALUES (?, ?, ?)
        ''',
          [id, playlist.device, playlist.id],
        );
      }
      _db.execute('DELETE FROM user_playlist_track WHERE playlist_id = ?', [
        id,
      ]);
      var position = 0;
      for (final path in nextTracks) {
        _db.execute(
          '''
          INSERT INTO user_playlist_track (playlist_id, track_key, position, added_at) VALUES (?, ?, ?, ?)
        ''',
          [id, path, position++, playlist.createdAt],
        );
      }
      if (preserveSyncState) {
        final now = DateTime.now().millisecondsSinceEpoch;
        for (final entry in _library.syncEngine.allState(
          SyncOpKind.playlistTrack,
        )) {
          if (entry.payload['playlistId'] != id) continue;
          _library._applyRemotePlaylistTrackEntry(
            playlistId: id,
            trackKey: entry.payload['trackKey'],
            audioSig: entry.payload['audioSig'],
            present: entry.payload['present'] == true,
            position: entry.payload['position'],
            entityId: entry.entityId,
            now: now,
          );
        }
      }
      if (playlistChanged) {
        updatedPlaylists++;
        changes.add(
          LibraryTransferChange(
            kind: LibraryTransferChangeKind.updatedPlaylist,
            title: effectiveName,
            detail: '${nextTracks.length}',
          ),
        );
      }
    }
    return updatedPlaylists;
  }
}

final class _TransferAssignment {
  const _TransferAssignment(
    this.id,
    this.track,
    this.existing, {
    this.matchedByAudioSig = false,
  });

  final String id;
  final _TransferTrack track;
  final _TransferCandidate? existing;
  final bool matchedByAudioSig;
}

bool _sameTransferStat(FileStat a, FileStat b) =>
    a.type == FileSystemEntityType.file &&
    b.type == FileSystemEntityType.file &&
    a.size == b.size &&
    a.modified == b.modified &&
    a.changed == b.changed;

bool _matchesTransferStat(String path, FileStat stat) =>
    FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.file &&
    _sameTransferStat(stat, File(path).statSync());

Future<bool> _validTransferArtwork(File file) async {
  final handle = await file.open();
  final Uint8List bytes;
  try {
    bytes = await handle.read(_maxArtworkBytes + 1);
  } finally {
    await handle.close();
  }
  if (!RemoteArtworkStore.isValidImageBytes(bytes)) return false;
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  try {
    final image = await ui.ImageDescriptor.encoded(buffer);
    try {
      return image.width > 0 &&
          image.height > 0 &&
          image.width <= 8192 &&
          image.height <= 8192 &&
          image.width * image.height <= 24000000;
    } finally {
      image.dispose();
    }
  } on Exception {
    return false;
  } finally {
    buffer.dispose();
  }
}

Future<_HashedFile?> _hashTransferFile(
  File file, {
  required int maxSize,
  Set<int>? allowedSizes,
  bool strict = true,
  void Function()? checkCancelled,
}) async {
  try {
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    final before = await file.stat();
    if (before.type != FileSystemEntityType.file ||
        before.size == 0 ||
        (allowedSizes != null && !allowedSizes.contains(before.size))) {
      return null;
    }
    if (before.size > maxSize) {
      throw const FormatException('A library transfer file is too large.');
    }
    final digest = _TransferDigest();
    var size = 0;
    await for (final chunk in file.openRead()) {
      checkCancelled?.call();
      size += chunk.length;
      if (size > before.size) {
        throw const FileSystemException(
          'A library file changed during transfer.',
        );
      }
      digest.input.add(chunk);
    }
    digest.input.close();
    if (size != before.size || !_sameTransferStat(before, await file.stat())) {
      throw const FileSystemException(
        'A library file changed during transfer.',
      );
    }
    return (blob: (hash: digest.value.toString(), size: size), stat: before);
  } on FileSystemException {
    if (strict) rethrow;
    return null;
  } on FormatException {
    if (strict) rethrow;
    return null;
  }
}

Stream<List<int>> _sendTransferFile(
  File file,
  _TransferBlob blob, {
  void Function(int bytes)? onBytes,
}) async* {
  final digest = _TransferDigest();
  var size = 0;
  await for (final chunk in file.openRead()) {
    size += chunk.length;
    if (size > blob.size) {
      throw const FileSystemException(
        'A library file changed during transfer.',
      );
    }
    digest.input.add(chunk);
    yield chunk;
    onBytes?.call(chunk.length);
  }
  digest.input.close();
  if (size != blob.size || digest.value.toString() != blob.hash) {
    throw const FileSystemException('A library file changed during transfer.');
  }
}

void _placeFile(
  File source,
  String path,
  List<File> published,
  List<Directory> createdDirectories,
) {
  final directory = File(path).parent;
  if (FileSystemEntity.typeSync(directory.path, followLinks: false) ==
      FileSystemEntityType.notFound) {
    directory.createSync();
    createdDirectories.add(directory);
  }
  if (FileSystemEntity.typeSync(directory.path, followLinks: false) !=
          FileSystemEntityType.directory ||
      FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.notFound) {
    throw const FileSystemException(
      'The library transfer destination is not safe.',
    );
  }
  published.add(source.renameSync(path));
}
