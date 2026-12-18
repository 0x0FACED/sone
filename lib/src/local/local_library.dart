import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';

import '../equalizer.dart';
import '../library.dart';
import '../lyrics.dart';
import '../network_proxy.dart';
import 'audio_metadata.dart';
import 'duplicate_detector.dart';
import 'remote_artwork.dart';
import 'remote_lyrics.dart';

export 'duplicate_detector.dart'
    show DuplicateCandidate, DuplicateDecision, DuplicateGroup;

part 'library_transfer_archive.dart';
part 'library_transfer_storage.dart';

@immutable
final class LocalFolder {
  const LocalFolder({
    required this.path,
    required this.label,
    required this.addedAtMs,
  });

  final String path;
  final String label;
  final int addedAtMs;

  String get sourceKey => 'local:$path';
}

@immutable
final class UserPlaylist {
  const UserPlaylist({
    required this.id,
    required this.name,
    required this.trackKeys,
    required this.createdAtMs,
    required this.updatedAtMs,
  });

  final String id;
  final String name;
  final List<String> trackKeys;
  final int createdAtMs;
  final int updatedAtMs;
}

enum LibraryTransferPhase {
  preparing,
  sendingManifest,
  receivingManifest,
  matching,
  awaitingRequest,
  transferring,
  committing,
}

@immutable
final class LibraryTransferProgress {
  const LibraryTransferProgress({
    required this.phase,
    this.completedItems = 0,
    this.totalItems = 0,
    this.transferredBytes = 0,
    this.totalBytes = 0,
    this.currentItem,
  });

  final LibraryTransferPhase phase;
  final int completedItems;
  final int totalItems;
  final int transferredBytes;
  final int totalBytes;
  final String? currentItem;

  double? get fraction {
    if (phase == LibraryTransferPhase.transferring) {
      if (totalBytes <= 0) return 1.0;
      return (transferredBytes / totalBytes).clamp(0.0, 1.0);
    }
    if (phase == LibraryTransferPhase.preparing ||
        phase == LibraryTransferPhase.matching) {
      if (totalItems <= 0) return null;
      return (completedItems / totalItems).clamp(0.0, 1.0);
    }
    return null;
  }
}

enum LibraryTransferChangeKind { addedTrack, updatedTrack, updatedPlaylist }

@immutable
final class LibraryTransferChange {
  const LibraryTransferChange({
    required this.kind,
    required this.title,
    this.detail,
  });

  final LibraryTransferChangeKind kind;
  final String title;
  final String? detail;
}

@immutable
final class LibraryTransferSummary {
  const LibraryTransferSummary({
    required this.received,
    required this.totalTracks,
    required this.transferredFiles,
    required this.skippedFiles,
    required this.transferredBytes,
    required this.addedTracks,
    required this.updatedTracks,
    required this.updatedPlaylists,
    required this.playlistsCount,
    required this.favoritesCount,
    required this.queueRestored,
    required this.changes,
  });

  final bool received;
  final int totalTracks;
  final int transferredFiles;
  final int skippedFiles;
  final int transferredBytes;
  final int addedTracks;
  final int updatedTracks;
  final int updatedPlaylists;
  final int playlistsCount;
  final int favoritesCount;
  final bool queueRestored;
  final List<LibraryTransferChange> changes;
}

/// Suggests common user media folders that exist on disk.
List<LocalFolder> defaultSuggestedFolders({Map<String, String>? environment}) {
  final List<String> candidates;
  if (environment == null && Platform.isAndroid) {
    candidates = const [
      '/storage/emulated/0/Music',
      '/storage/emulated/0/Download',
      '/storage/emulated/0/Downloads',
      '/storage/emulated/0/Telegram',
    ];
  } else {
    final env = environment ?? Platform.environment;
    final home = _homeDirectory(env);
    if (home == null) return const [];
    candidates = <String>[
      _join(home, 'Music'),
      _join(home, 'Downloads'),
      _join(_join(home, 'Downloads'), 'Telegram Desktop'),
    ];
  }
  final seen = <String>{};
  final result = <LocalFolder>[];
  for (final raw in candidates) {
    final dir = Directory(raw);
    if (!dir.existsSync()) continue;
    final resolved = _normalizeFolderPath(dir.path);
    if (seen.add(resolved)) {
      result.add(
        LocalFolder(
          path: resolved,
          label: _folderBasename(resolved),
          addedAtMs: 0,
        ),
      );
    }
  }
  return result;
}

/// Returns the platform-appropriate path for Sone's local catalog SQLite file.
String? defaultLocalDatabasePath({Map<String, String>? environment}) {
  final env = environment ?? Platform.environment;
  if (Platform.isWindows) {
    final base = env['LOCALAPPDATA'] ?? env['APPDATA'];
    if (base != null && base.isNotEmpty) {
      return _join(_join(base, 'sone'), 'local.sqlite');
    }
  } else if (Platform.isMacOS) {
    final home = _homeDirectory(env);
    if (home != null) {
      return _join(
        _join(_join(home, 'Library'), 'Application Support'),
        'sone/local.sqlite',
      );
    }
  } else {
    final xdg = env['XDG_DATA_HOME'];
    if (xdg != null && xdg.startsWith('/')) {
      return _join(_join(xdg, 'sone'), 'local.sqlite');
    }
    final home = _homeDirectory(env);
    if (home != null && home.startsWith('/')) {
      return _join(_join(_join(home, '.local'), 'share'), 'sone/local.sqlite');
    }
  }
  return null;
}

String? _homeDirectory(Map<String, String> env) {
  final home = env['HOME'] ?? env['USERPROFILE'];
  if (home == null || home.isEmpty) return null;
  return home;
}

String _join(String a, String b) {
  final sep = Platform.pathSeparator;
  final cleanA = a.endsWith(sep) || a.endsWith('/')
      ? a.substring(0, a.length - 1)
      : a;
  final cleanB = b.startsWith(sep) || b.startsWith('/') ? b.substring(1) : b;
  return '$cleanA$sep$cleanB';
}

String _normalizeFolderPath(String path) {
  final sep = Platform.pathSeparator;
  var normalized = Directory(path).absolute.path;
  while (normalized.length > 1 &&
      (normalized.endsWith(sep) || normalized.endsWith('/'))) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return normalized;
}

String _folderBasename(String path) {
  final slash = path.lastIndexOf(Platform.pathSeparator);
  final unixSlash = path.lastIndexOf('/');
  final index = slash > unixSlash ? slash : unixSlash;
  if (index < 0 || index + 1 >= path.length) return path;
  return path.substring(index + 1);
}

final class _CachedEntry {
  const _CachedEntry({
    required this.path,
    required this.folderPath,
    required this.mtimeMs,
    required this.size,
    required this.title,
    required this.artist,
    required this.album,
    required this.durationUs,
    required this.durationRevision,
    required this.metadataRevision,
    this.albumArtist = '',
    this.artistsJson = '',
    this.audioSig = '',
  });

  final String path;
  final String folderPath;
  final int mtimeMs;
  final int size;
  final String title;
  final String artist;
  final String album;
  final int durationUs;
  final int durationRevision;
  final int metadataRevision;
  final String albumArtist;
  final String artistsJson;
  final String audioSig;
}

/// Persisted configuration for blurred now-playing artwork backdrops.
const double kMinUiScale = 0.7;
const double kMaxUiScale = 2.0;
const double kUiScaleStep = 0.1;

/// Clamps and rounds desktop UI zoom to 10% increments within `[0.7, 2.0]`.
double normalizeUiScale(double value) {
  if (!value.isFinite) return 1.0;
  final clamped = value.clamp(kMinUiScale, kMaxUiScale);
  return (clamped * 10).round() / 10.0;
}

final class AmbientArtworkPrefs {
  const AmbientArtworkPrefs({
    this.enabled = true,
    this.onMain = true,
    this.inMiniPlayer = true,
    this.inPlayer = true,
  });

  final bool enabled;
  final bool onMain;
  final bool inMiniPlayer;
  final bool inPlayer;

  bool get activeOnMain => enabled && onMain;
  bool get activeInMiniPlayer => enabled && inMiniPlayer;
  bool get activeInPlayer => enabled && inPlayer;
  bool get anyActive => activeOnMain || activeInMiniPlayer || activeInPlayer;

  AmbientArtworkPrefs copyWith({
    bool? enabled,
    bool? onMain,
    bool? inMiniPlayer,
    bool? inPlayer,
  }) => AmbientArtworkPrefs(
    enabled: enabled ?? this.enabled,
    onMain: onMain ?? this.onMain,
    inMiniPlayer: inMiniPlayer ?? this.inMiniPlayer,
    inPlayer: inPlayer ?? this.inPlayer,
  );

  String encode() =>
      '${enabled ? 1 : 0},${onMain ? 1 : 0},${inMiniPlayer ? 1 : 0},${inPlayer ? 1 : 0}';

  static AmbientArtworkPrefs decode(String raw) {
    final parts = raw.split(',');
    if (parts.length != 4) return const AmbientArtworkPrefs();
    return AmbientArtworkPrefs(
      enabled: parts[0] != '0',
      onMain: parts[1] != '0',
      inMiniPlayer: parts[2] != '0',
      inPlayer: parts[3] != '0',
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AmbientArtworkPrefs &&
      other.enabled == enabled &&
      other.onMain == onMain &&
      other.inMiniPlayer == inMiniPlayer &&
      other.inPlayer == inPlayer;

  @override
  int get hashCode => Object.hash(enabled, onMain, inMiniPlayer, inPlayer);
}

/// Curated accent color presets tuned for Sone's dark surfaces.
enum AccentColorPreset {
  mint(0xFFAAD8BE),
  sky(0xFF98C4EC),
  lavender(0xFFC2B0ED),
  coral(0xFFEAA4A4),
  amber(0xFFE7C389),
  silver(0xFFCED3DC);

  const AccentColorPreset(this.argb);

  final int argb;

  static AccentColorPreset parse(String raw) {
    for (final preset in values) {
      if (preset.name == raw) return preset;
    }
    return AccentColorPreset.mint;
  }
}

/// Persisted configuration for UI and logo accent color.
@immutable
final class AccentPrefs {
  const AccentPrefs({
    this.preset = AccentColorPreset.mint,
    this.followArtwork = false,
  });

  final AccentColorPreset preset;
  final bool followArtwork;

  AccentPrefs copyWith({AccentColorPreset? preset, bool? followArtwork}) =>
      AccentPrefs(
        preset: preset ?? this.preset,
        followArtwork: followArtwork ?? this.followArtwork,
      );

  String encode() => '${preset.name}:${followArtwork ? 1 : 0}';

  static AccentPrefs decode(String raw) {
    final parts = raw.split(':');
    if (parts.length != 2) return const AccentPrefs();
    return AccentPrefs(
      preset: AccentColorPreset.parse(parts[0]),
      followArtwork: parts[1] == '1',
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AccentPrefs &&
      other.preset == preset &&
      other.followArtwork == followArtwork;

  @override
  int get hashCode => Object.hash(preset, followArtwork);
}

/// Persisted configuration for crossfading between consecutive tracks.
@immutable
final class CrossfadePrefs {
  const CrossfadePrefs({
    this.enabled = false,
    this.durationSeconds = defaultDurationSeconds,
  });

  static const int minDurationSeconds = 1;
  static const int maxDurationSeconds = 6;
  static const int defaultDurationSeconds = 3;

  final bool enabled;
  final int durationSeconds;

  int get clampedDurationSeconds =>
      durationSeconds.clamp(minDurationSeconds, maxDurationSeconds);

  Duration get duration =>
      enabled ? Duration(seconds: clampedDurationSeconds) : Duration.zero;

  CrossfadePrefs copyWith({bool? enabled, int? durationSeconds}) =>
      CrossfadePrefs(
        enabled: enabled ?? this.enabled,
        durationSeconds: (durationSeconds ?? this.durationSeconds).clamp(
          minDurationSeconds,
          maxDurationSeconds,
        ),
      );

  String encode() => '${enabled ? 1 : 0}:$clampedDurationSeconds';

  static CrossfadePrefs decode(String raw) {
    final parts = raw.split(':');
    if (parts.length != 2) return const CrossfadePrefs();
    final seconds = int.tryParse(parts[1]);
    return CrossfadePrefs(
      enabled: parts[0] == '1',
      durationSeconds: (seconds ?? defaultDurationSeconds).clamp(
        minDurationSeconds,
        maxDurationSeconds,
      ),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is CrossfadePrefs &&
      other.enabled == enabled &&
      other.clampedDurationSeconds == clampedDurationSeconds;

  @override
  int get hashCode => Object.hash(enabled, clampedDurationSeconds);
}

/// Abstract lookup contract consumed by UI artwork widgets without coupling
/// widgets to SQLite or HTTP details.
abstract interface class RemoteArtworkResolver implements Listenable {
  bool get remoteArtworkEnabled;
  int get artworkRevision;

  bool isKnownNoEmbedded(String path);

  void markEmbeddedResult(String path, {required bool hasEmbedded});

  bool hasCustomArtwork(String path);

  Future<Uint8List?> readCustomArtwork(String path);

  Future<Uint8List?> readCachedRemoteArtwork({
    required String title,
    required String artist,
    required String album,
  });

  Future<Uint8List?> resolveRemoteArtwork({
    required String title,
    required String artist,
    required String album,
    bool priority = false,
    bool Function()? isCancelled,
  });
}

/// SQLite-backed store and incremental scanner for local audio folders.
final class LocalLibraryController extends ChangeNotifier
    implements RemoteArtworkResolver, LyricsResolver {
  LocalLibraryController._(
    this._db,
    this._readMetadata,
    Directory artworkCacheDir,
    this._customArtworkDir,
    bool remoteArtworkNetwork,
    List<LocalFolder> initialSeed, {
    required Future<Set<String>> Function(Set<String>)? deleteSharedFiles,
    RemoteHttpGet? remoteHttpGet,
    List<RemoteArtworkSource>? remoteSources,
  }) : _deleteSharedFiles = deleteSharedFiles {
    _ensureSchema();
    _remoteArtwork = RemoteArtworkStore(
      db: _db,
      cacheDir: artworkCacheDir,
      networkEnabled: remoteArtworkNetwork,
      httpGet: remoteHttpGet,
      sources: remoteSources,
    );
    _remoteLyrics = RemoteLyricsStore(
      db: _db,
      networkEnabled: remoteArtworkNetwork,
      httpGet: remoteHttpGet,
    );
    _seedIfNeeded(initialSeed);
    _reloadPreferences();
    _reloadFromDb();
  }

  static LocalLibraryController openSync({
    String? databasePath,
    List<LocalFolder>? defaultFolders,
    Future<AudioMetadata> Function(String path) readMetadata =
        readAudioMetadata,
    bool remoteArtworkNetwork = false,
    Future<Set<String>> Function(Set<String>)? deleteSharedFiles,
    RemoteHttpGet? remoteHttpGet,
    List<RemoteArtworkSource>? remoteSources,
  }) {
    final resolvedPath = databasePath ?? defaultLocalDatabasePath();
    if (resolvedPath == null) {
      throw StateError('Could not determine local storage directory.');
    }
    final dbFile = File(resolvedPath);
    dbFile.parent.createSync(recursive: true);
    final cacheDir = Directory(
      '${dbFile.parent.path}${Platform.pathSeparator}artwork_cache',
    );
    final customArtworkDir = Directory(
      '${dbFile.parent.path}${Platform.pathSeparator}custom_artwork',
    );
    final db = sqlite3.open(resolvedPath);
    try {
      final seed =
          defaultFolders ??
          defaultSuggestedFolders()
              .where((folder) {
                final name = _folderBasename(folder.path);
                return name == 'Music' ||
                    name == 'Download' ||
                    name == 'Downloads';
              })
              .toList(growable: false);
      return LocalLibraryController._(
        db,
        readMetadata,
        cacheDir,
        customArtworkDir,
        remoteArtworkNetwork,
        seed,
        deleteSharedFiles: deleteSharedFiles,
        remoteHttpGet: remoteHttpGet,
        remoteSources: remoteSources,
      );
    } catch (_) {
      db.dispose();
      rethrow;
    }
  }

  static Future<LocalLibraryController> open({
    String? databasePath,
    List<LocalFolder>? defaultFolders,
    Future<AudioMetadata> Function(String path) readMetadata =
        readAudioMetadata,
    bool remoteArtworkNetwork = true,
    Future<Set<String>> Function(Set<String>)? deleteSharedFiles,
  }) async {
    var resolvedPath = databasePath ?? defaultLocalDatabasePath();
    if (resolvedPath == null) {
      final supportDir = await getApplicationSupportDirectory();
      resolvedPath = _join(supportDir.path, 'local.sqlite');
    }
    return openSync(
      databasePath: resolvedPath,
      defaultFolders: defaultFolders,
      readMetadata: readMetadata,
      remoteArtworkNetwork: remoteArtworkNetwork,
      deleteSharedFiles: deleteSharedFiles,
    );
  }

  final Database _db;
  final Future<AudioMetadata> Function(String path) _readMetadata;
  final Future<Set<String>> Function(Set<String>)? _deleteSharedFiles;
  final Directory _customArtworkDir;
  late final Directory _transferredMusicDir = Directory(
    _join(
      _customArtworkDir.parent.resolveSymbolicLinksSync(),
      _transferDirectoryName,
    ),
  );
  late final RemoteArtworkStore _remoteArtwork;
  late final RemoteLyricsStore _remoteLyrics;
  final Map<String, bool> _knownEmbeddedArt = {};
  final Map<String, ({String title, String artist, String artworkPath})>
  _trackOverrides = {};

  final Set<String> _removedPaths = {};
  Set<String> _favoritePaths = const {};

  static const int _durationRevision = 2;
  static const int _metadataRevision = 2;
  bool _disposed = false;
  bool _scanning = false;
  bool _remoteArtworkEnabled = true;
  bool _remoteLyricsEnabled = true;
  AmbientArtworkPrefs _ambientArtworkPrefs = const AmbientArtworkPrefs();
  AccentPrefs _accentPrefs = const AccentPrefs();
  CrossfadePrefs _crossfadePrefs = const CrossfadePrefs();
  EqualizerPrefs _equalizerPrefs = EqualizerPrefs();
  NetworkProxyPrefs _networkProxyPrefs = const NetworkProxyPrefs();
  double _uiScale = 1.0;
  String? _error;
  int _generation = 0;
  int _artworkRevision = 0;
  int _playlistSeq = 0;
  Future<void>? _activeScan;
  _LibraryTransferStore? _activeImport;

  List<LocalFolder> _folders = const [];
  List<Track> _tracks = const [];
  List<UserPlaylist> _userPlaylists = const [];
  List<DuplicateGroup> _pendingDuplicateGroups = const [];

  List<LocalFolder> get folders => _folders;
  List<Track> get tracks => _tracks;
  List<UserPlaylist> get userPlaylists => _userPlaylists;
  List<DuplicateGroup> get pendingDuplicateGroups => _pendingDuplicateGroups;
  bool get scanning => _scanning;
  String? get error => _error;
  @override
  bool get remoteArtworkEnabled => _remoteArtworkEnabled;
  @override
  bool get remoteLyricsEnabled => _remoteLyricsEnabled;
  AmbientArtworkPrefs get ambientArtworkPrefs => _ambientArtworkPrefs;
  AccentPrefs get accentPrefs => _accentPrefs;
  CrossfadePrefs get crossfadePrefs => _crossfadePrefs;
  EqualizerPrefs get equalizerPrefs => _equalizerPrefs;
  NetworkProxyPrefs get networkProxyPrefs => _networkProxyPrefs;
  double get uiScale => _uiScale;
  @override
  int get artworkRevision => _artworkRevision;

  Set<String> get favoritePaths => _favoritePaths;

  void setFavorite(String path, bool favorite) {
    if (_disposed || _favoritePaths.contains(path) == favorite) return;
    if (favorite) {
      _db.execute(
        '''
        INSERT OR IGNORE INTO local_favorite (path)
        SELECT path FROM local_track WHERE path = ?
      ''',
        [path],
      );
      if (_db.updatedRows == 0) return;
      _favoritePaths = UnmodifiableSetView({..._favoritePaths, path});
    } else {
      _db.execute('DELETE FROM local_favorite WHERE path = ?', [path]);
      _favoritePaths = UnmodifiableSetView({..._favoritePaths}..remove(path));
    }
    notifyListeners();
  }

  /// Looks up a local track by storage key, even if duplicate filtering hides it.
  Track? trackForPath(String path) {
    if (_disposed) return null;
    final rows = _db.select(
      '''
      SELECT folder_path, title, artist, album, album_artist, artists_json, duration_us
      FROM local_track WHERE path = ?
    ''',
      [path],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    return _toTrackWithOverride(
      path: path,
      folderPath: row['folder_path'] as String,
      title: row['title'] as String,
      artist: row['artist'] as String,
      album: row['album'] as String,
      albumArtist: row['album_artist'] as String,
      artistsJson: row['artists_json'] as String,
      durationUs: row['duration_us'] as int,
    );
  }

  bool isTransferredFolder(String path) =>
      _normalizeFolderPath(path) == _transferredMusicDir.path;

  /// Streams the visible local catalog and playable media, omitting hidden
  /// duplicates and remapping any playlist, favorite, or queue references.
  ///
  /// [favorites] supplements persisted local favorites. Unavailable or nonlocal
  /// keys are omitted from playlists and playback; the queue index is remapped.
  Stream<List<int>> exportLibrary({
    List<String> favorites = const [],
    List<String> queue = const [],
    int? queueIndex,
    int positionMs = 0,
  }) => _LibraryTransferStore(this).export(
    favorites: favorites,
    queue: queue,
    queueIndex: queueIndex,
    positionMs: positionMs,
  );

  /// Prepares a delta export whose [head] yields the manifest and whose [tail]
  /// streams only the media/artwork indices requested by the receiver.
  ({
    Stream<List<int>> head,
    Stream<List<int>> Function(Uint8List request) tail,
    Future<LibraryTransferSummary> summary,
  })
  exportLibraryDelta({
    List<String> favorites = const [],
    List<String> queue = const [],
    int? queueIndex,
    int positionMs = 0,
    void Function(LibraryTransferProgress progress)? onProgress,
  }) {
    final exchange = _LibraryTransferStore(this, onProgress: onProgress)
        .exportDelta(
          favorites: favorites,
          queue: queue,
          queueIndex: queueIndex,
          positionMs: positionMs,
        );
    return (
      head: exchange.head,
      tail: (Uint8List request) => exchange.tail(request),
      summary: exchange.summary,
    );
  }

  /// Imports a complete, verified archive. Returned keys are local to this DB.
  ///
  /// Matching uses exact file bytes, not tags or the UI duplicate heuristic.
  /// A file edited on disk is a distinct version; overrides stored only in
  /// Sone update the existing byte match without modifying the audio file.
  Future<
    ({
      List<String> touchedTracks,
      List<String> favorites,
      List<String> queue,
      int? queueIndex,
      int positionMs,
      LibraryTransferSummary summary,
    })
  >
  importLibrary(
    Stream<List<int>> data, {
    bool Function()? isCancelled,
    void Function(LibraryTransferProgress progress)? onProgress,
  }) => _runImport(
    (store) => store.receive(data),
    isCancelled: isCancelled,
    onProgress: onProgress,
  );

  /// Imports a library via two-phase delta negotiation, downloading only blobs
  /// not already matched by SHA-256 on this device.
  Future<
    ({
      List<String> touchedTracks,
      List<String> favorites,
      List<String> queue,
      int? queueIndex,
      int positionMs,
      LibraryTransferSummary summary,
    })
  >
  importLibraryDelta(
    Stream<List<int>> head,
    Future<Stream<List<int>>> Function(
      Future<List<int>> Function() buildRequest,
    )
    requestBlobs, {
    bool Function()? isCancelled,
    void Function(LibraryTransferProgress progress)? onProgress,
  }) => _runImport(
    (store) => store.receiveDelta(head, requestBlobs),
    isCancelled: isCancelled,
    onProgress: onProgress,
  );

  Future<T> _runImport<T>(
    Future<T> Function(_LibraryTransferStore store) action, {
    bool Function()? isCancelled,
    void Function(LibraryTransferProgress progress)? onProgress,
  }) async {
    if (_disposed) throw StateError('The local library is closed.');
    if (_activeImport != null) {
      throw StateError('A library import is already in progress.');
    }
    final transfer = _activeImport = _LibraryTransferStore(
      this,
      isCancelled: isCancelled,
      onProgress: onProgress,
    );
    try {
      return await action(transfer);
    } finally {
      _activeImport = null;
    }
  }

  void _refreshAfterTransfer({required bool artworkChanged}) {
    if (artworkChanged) _artworkRevision++;
    _reloadPreferences();
    _reloadFromDb();
    notifyListeners();
  }

  @override
  bool isKnownNoEmbedded(String path) => _knownEmbeddedArt[path] == false;

  @override
  bool hasCustomArtwork(String path) =>
      (_trackOverrides[path]?.artworkPath ?? '').isNotEmpty;

  @override
  Future<Uint8List?> readCustomArtwork(String path) async {
    if (_disposed) return null;
    final artPath = _trackOverrides[path]?.artworkPath ?? '';
    if (artPath.isEmpty) return null;
    final file = File(artPath);
    try {
      if (await file.exists()) {
        final bytes = await file.readAsBytes();
        if (RemoteArtworkStore.isValidImageBytes(bytes)) return bytes;
      }
    } on FileSystemException {
      // Clear stale path if missing/unreadable.
    }
    return null;
  }

  /// Resolves the highest-priority artwork bytes for [track] across custom
  /// overrides, embedded tags, and remote artwork caches.
  Future<Uint8List?> resolveTrackArtwork(
    Track track, {
    bool priority = false,
  }) async {
    final path = track.localPath;
    if (path != null) {
      final custom = await readCustomArtwork(path);
      if (custom != null) return custom;
      if (!isKnownNoEmbedded(path)) {
        final embedded = await readAudioArtwork(path);
        markEmbeddedResult(path, hasEmbedded: embedded != null);
        if (embedded != null) return embedded;
      }
    }
    return resolveRemoteArtwork(
      title: track.title,
      artist: track.artist,
      album: track.album,
      priority: priority,
    );
  }

  /// Updates persisted user overrides for a local track's metadata and cover art.
  Future<void> updateTrackMetadata({
    required String path,
    required String title,
    required String artist,
    Uint8List? artworkBytes,
    bool clearArtwork = false,
  }) async {
    if (_disposed) return;
    String? newArtPath;
    if (artworkBytes != null &&
        RemoteArtworkStore.isValidImageBytes(artworkBytes)) {
      await _customArtworkDir.create(recursive: true);
      final targetPath = _join(
        _customArtworkDir.path,
        '${_stableHash53(path).toRadixString(16)}.img',
      );
      final temp = File('$targetPath.tmp');
      await temp.writeAsBytes(artworkBytes);
      await temp.rename(targetPath);
      newArtPath = targetPath;
    }

    if (_disposed) return;
    final previousArtPath = _trackOverrides[path]?.artworkPath ?? '';
    final nextArtPath = newArtPath ?? (clearArtwork ? '' : previousArtPath);
    final normalizedTitle = title.trim();
    final normalizedArtist = artist.trim();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _trackOverrides[path] = (
      title: normalizedTitle,
      artist: normalizedArtist,
      artworkPath: nextArtPath,
    );
    _db.execute(
      '''
      INSERT INTO local_track_override (path, title, artist, artwork_path, updated_at)
      VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(path) DO UPDATE SET
        title = excluded.title,
        artist = excluded.artist,
        artwork_path = excluded.artwork_path,
        updated_at = excluded.updated_at
      ''',
      [path, normalizedTitle, normalizedArtist, nextArtPath, nowMs],
    );
    if (previousArtPath.isNotEmpty && previousArtPath != nextArtPath) {
      _deleteFileQuietly(previousArtPath);
    }
    if (artworkBytes != null || clearArtwork) {
      _artworkRevision++;
    }
    _reloadFromDb();
    notifyListeners();
  }

  static void _deleteFileQuietly(String filePath) {
    try {
      final file = File(filePath);
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      // Ignore cleanup failure for removed temp/custom cover files.
    }
  }

  @override
  void markEmbeddedResult(String path, {required bool hasEmbedded}) {
    if (_disposed || _knownEmbeddedArt[path] == hasEmbedded) return;
    _knownEmbeddedArt[path] = hasEmbedded;
    _db.execute(
      '''
      INSERT INTO local_embedded_art (path, has_embedded) VALUES (?, ?)
      ON CONFLICT(path) DO UPDATE SET has_embedded = excluded.has_embedded
      ''',
      [path, hasEmbedded ? 1 : 0],
    );
  }

  void _reloadPreferences() {
    final rows = _db.select(
      "SELECT value FROM local_meta WHERE key = 'remote_artwork_enabled'",
    );
    if (rows.isNotEmpty) {
      _remoteArtworkEnabled = rows.first['value'] != '0';
    }
    final lyricsRows = _db.select(
      "SELECT value FROM local_meta WHERE key = 'remote_lyrics_enabled'",
    );
    if (lyricsRows.isNotEmpty) {
      _remoteLyricsEnabled = lyricsRows.first['value'] != '0';
    }
    final ambientRows = _db.select(
      "SELECT value FROM local_meta WHERE key = 'ambient_artwork'",
    );
    if (ambientRows.isNotEmpty) {
      _ambientArtworkPrefs = AmbientArtworkPrefs.decode(
        ambientRows.first['value'] as String,
      );
    }
    final accentRows = _db.select(
      "SELECT value FROM local_meta WHERE key = 'accent_theme'",
    );
    if (accentRows.isNotEmpty) {
      _accentPrefs = AccentPrefs.decode(accentRows.first['value'] as String);
    }
    final crossfadeRows = _db.select(
      "SELECT value FROM local_meta WHERE key = 'crossfade'",
    );
    if (crossfadeRows.isNotEmpty) {
      _crossfadePrefs = CrossfadePrefs.decode(
        crossfadeRows.first['value'] as String,
      );
    }
    final eqRows = _db.select(
      "SELECT value FROM local_meta WHERE key = 'equalizer'",
    );
    if (eqRows.isNotEmpty) {
      _equalizerPrefs = EqualizerPrefs.decode(eqRows.first['value'] as String);
    }
    final proxyRows = _db.select(
      "SELECT value FROM local_meta WHERE key = 'network_proxy'",
    );
    if (proxyRows.isNotEmpty) {
      _networkProxyPrefs = NetworkProxyPrefs.decode(
        proxyRows.first['value'] as String,
      );
    }
    final uiScaleRows = _db.select(
      "SELECT value FROM local_meta WHERE key = 'ui_scale'",
    );
    if (uiScaleRows.isNotEmpty) {
      final parsed = double.tryParse(uiScaleRows.first['value'] as String);
      if (parsed != null) _uiScale = normalizeUiScale(parsed);
    }
    _knownEmbeddedArt.clear();
    final embeddedRows = _db.select(
      'SELECT path, has_embedded FROM local_embedded_art',
    );
    for (final row in embeddedRows) {
      _knownEmbeddedArt[row['path'] as String] =
          (row['has_embedded'] as int) != 0;
    }
    _trackOverrides.clear();
    final overrideRows = _db.select(
      'SELECT path, title, artist, artwork_path FROM local_track_override',
    );
    for (final row in overrideRows) {
      _trackOverrides[row['path'] as String] = (
        title: row['title'] as String,
        artist: row['artist'] as String,
        artworkPath: row['artwork_path'] as String,
      );
    }
    final favorites = _db
        .select('SELECT path FROM local_favorite')
        .map((row) => row['path'] as String)
        .toSet();
    if (!setEquals(favorites, _favoritePaths)) {
      _favoritePaths = UnmodifiableSetView(favorites);
    }
    _removedPaths
      ..clear()
      ..addAll(
        _db
            .select('SELECT path FROM local_removed_track')
            .map((row) => row['path'] as String),
      );
  }

  Future<void> setRemoteArtworkEnabled(bool enabled) async {
    if (_disposed || _remoteArtworkEnabled == enabled) return;
    _remoteArtworkEnabled = enabled;
    _db.execute(
      "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('remote_artwork_enabled', ?)",
      [enabled ? '1' : '0'],
    );
    notifyListeners();
  }

  Future<void> setRemoteLyricsEnabled(bool enabled) async {
    if (_disposed || _remoteLyricsEnabled == enabled) return;
    _remoteLyricsEnabled = enabled;
    _db.execute(
      "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('remote_lyrics_enabled', ?)",
      [enabled ? '1' : '0'],
    );
    notifyListeners();
  }

  Future<void> setAmbientArtworkPrefs(AmbientArtworkPrefs prefs) async {
    if (_disposed || _ambientArtworkPrefs == prefs) return;
    _ambientArtworkPrefs = prefs;
    _db.execute(
      "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('ambient_artwork', ?)",
      [prefs.encode()],
    );
    notifyListeners();
  }

  Future<void> setAccentPrefs(AccentPrefs prefs) async {
    if (_disposed || _accentPrefs == prefs) return;
    _accentPrefs = prefs;
    _db.execute(
      "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('accent_theme', ?)",
      [prefs.encode()],
    );
    notifyListeners();
  }

  Future<void> setUiScale(double scale) async {
    final normalized = normalizeUiScale(scale);
    if (_disposed || _uiScale == normalized) return;
    _uiScale = normalized;
    _db.execute(
      "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('ui_scale', ?)",
      [normalized.toStringAsFixed(1)],
    );
    notifyListeners();
  }

  Future<void> setCrossfadePrefs(CrossfadePrefs prefs) async {
    final normalized = prefs.copyWith();
    if (_disposed || _crossfadePrefs == normalized) return;
    _crossfadePrefs = normalized;
    _db.execute(
      "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('crossfade', ?)",
      [normalized.encode()],
    );
    notifyListeners();
  }

  Future<void> setEqualizerPrefs(EqualizerPrefs prefs) async {
    if (_disposed || _equalizerPrefs == prefs) return;
    _equalizerPrefs = prefs;
    _db.execute(
      "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('equalizer', ?)",
      [prefs.encode()],
    );
    notifyListeners();
  }

  Future<void> setNetworkProxyPrefs(NetworkProxyPrefs prefs) async {
    final normalized = prefs.normalized();
    if (_disposed || _networkProxyPrefs == normalized) return;
    _networkProxyPrefs = normalized;
    _db.execute(
      "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('network_proxy', ?)",
      [normalized.encode()],
    );
    notifyListeners();
  }

  @override
  Future<Uint8List?> readCachedRemoteArtwork({
    required String title,
    required String artist,
    required String album,
  }) => _remoteArtwork.readCached(title: title, artist: artist, album: album);

  @override
  Future<Uint8List?> resolveRemoteArtwork({
    required String title,
    required String artist,
    required String album,
    bool priority = false,
    bool Function()? isCancelled,
  }) => _remoteArtwork.resolve(
    title: title,
    artist: artist,
    album: album,
    allowNetwork: _remoteArtworkEnabled,
    priority: priority,
    isCancelled: isCancelled,
  );

  @override
  Future<LyricsLookupResult> resolveLyrics({
    required String title,
    required String artist,
    required String album,
    required Duration duration,
    String? localPath,
    bool forceRefresh = false,
    bool Function()? isCancelled,
  }) => _remoteLyrics.resolve(
    title: title,
    artist: artist,
    album: album,
    duration: duration,
    localPath: localPath,
    allowNetwork: _remoteLyricsEnabled,
    forceRefresh: forceRefresh,
    isCancelled: isCancelled,
  );

  void _ensureSchema() {
    _db.execute('''
      PRAGMA foreign_keys = ON;
      CREATE TABLE IF NOT EXISTS local_meta (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS local_folder (
        path TEXT PRIMARY KEY,
        label TEXT NOT NULL,
        added_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS local_track (
        path TEXT PRIMARY KEY,
        folder_path TEXT NOT NULL REFERENCES local_folder(path) ON DELETE CASCADE,
        mtime_ms INTEGER NOT NULL,
        size INTEGER NOT NULL,
        title TEXT NOT NULL,
        artist TEXT NOT NULL,
        album TEXT NOT NULL,
        duration_us INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS local_embedded_art (
        path TEXT PRIMARY KEY,
        has_embedded INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS local_track_override (
        path TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        artist TEXT NOT NULL,
        artwork_path TEXT NOT NULL DEFAULT '',
        updated_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS local_removed_track (
        path TEXT PRIMARY KEY
      );
      CREATE TABLE IF NOT EXISTS user_playlist (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS user_playlist_track (
        playlist_id TEXT NOT NULL REFERENCES user_playlist(id) ON DELETE CASCADE,
        track_key TEXT NOT NULL,
        position INTEGER NOT NULL,
        added_at INTEGER NOT NULL,
        PRIMARY KEY (playlist_id, track_key)
      );
      CREATE TABLE IF NOT EXISTS local_duplicate_decision (
        path TEXT PRIMARY KEY,
        group_key TEXT NOT NULL,
        decision TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS local_favorite (
        path TEXT PRIMARY KEY
      );
      CREATE TABLE IF NOT EXISTS local_transfer_media (
        path TEXT PRIMARY KEY
      );
      CREATE TABLE IF NOT EXISTS local_transfer_track (
        device TEXT NOT NULL,
        track_id TEXT NOT NULL,
        path TEXT NOT NULL REFERENCES local_track(path) ON DELETE CASCADE,
        PRIMARY KEY (device, track_id)
      );
      CREATE INDEX IF NOT EXISTS idx_local_transfer_track_path
        ON local_transfer_track(path);
      CREATE TABLE IF NOT EXISTS local_transfer_playlist (
        playlist_id TEXT PRIMARY KEY REFERENCES user_playlist(id) ON DELETE CASCADE,
        origin_device TEXT NOT NULL,
        origin_id TEXT NOT NULL,
        UNIQUE (origin_device, origin_id)
      );
      CREATE INDEX IF NOT EXISTS idx_local_track_folder
        ON local_track(folder_path);
      CREATE INDEX IF NOT EXISTS idx_user_playlist_track_order
        ON user_playlist_track(playlist_id, position, added_at);
    ''');
    final cols = _db.select('PRAGMA table_info(local_track)');
    final hasAudioSig = cols.any((row) => row['name'] == 'audio_sig');
    if (!hasAudioSig) {
      _db.execute(
        "ALTER TABLE local_track ADD COLUMN audio_sig TEXT NOT NULL DEFAULT ''",
      );
    }
    if (!cols.any((row) => row['name'] == 'duration_revision')) {
      _db.execute(
        'ALTER TABLE local_track ADD COLUMN duration_revision INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!cols.any((row) => row['name'] == 'metadata_revision')) {
      _db.execute(
        'ALTER TABLE local_track ADD COLUMN metadata_revision INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!cols.any((row) => row['name'] == 'album_artist')) {
      _db.execute(
        "ALTER TABLE local_track ADD COLUMN album_artist TEXT NOT NULL DEFAULT ''",
      );
    }
    if (!cols.any((row) => row['name'] == 'artists_json')) {
      _db.execute(
        "ALTER TABLE local_track ADD COLUMN artists_json TEXT NOT NULL DEFAULT ''",
      );
    }
  }

  void _seedIfNeeded(List<LocalFolder> seed) {
    final alreadySeeded = _db.select(
      "SELECT value FROM local_meta WHERE key = 'seeded_defaults'",
    );
    if (alreadySeeded.isNotEmpty) return;
    _db.execute('BEGIN');
    try {
      final now = DateTime.now().millisecondsSinceEpoch;
      final insert = _db.prepare(
        'INSERT OR IGNORE INTO local_folder (path, label, added_at) VALUES (?, ?, ?)',
      );
      try {
        for (final folder in seed) {
          if (Directory(folder.path).existsSync()) {
            insert.execute([
              _normalizeFolderPath(folder.path),
              folder.label,
              now,
            ]);
          }
        }
      } finally {
        insert.dispose();
      }
      _db.execute(
        "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('seeded_defaults', '1')",
      );
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void _reloadFromDb() {
    final folderRows = _db.select(
      'SELECT path, label, added_at FROM local_folder ORDER BY added_at ASC, label ASC',
    );
    _folders = UnmodifiableListView([
      for (final row in folderRows)
        LocalFolder(
          path: row['path'] as String,
          label: row['label'] as String,
          addedAtMs: row['added_at'] as int,
        ),
    ]);

    final trackRows = _db.select('''
      SELECT path, folder_path, mtime_ms, size, title, artist, album, album_artist, artists_json, duration_us, audio_sig
      FROM local_track
      ORDER BY LOWER(artist) ASC, LOWER(album) ASC, LOWER(title) ASC, path ASC
    ''');
    final decisionRows = _db.select(
      'SELECT path, decision FROM local_duplicate_decision',
    );
    final decisions = <String, DuplicateDecision>{};
    for (final row in decisionRows) {
      final path = row['path'] as String;
      final value = row['decision'] as String;
      decisions[path] = value == 'hidden'
          ? DuplicateDecision.hidden
          : DuplicateDecision.keep;
    }

    final candidates = <DuplicateCandidate>[
      for (final row in trackRows)
        DuplicateCandidate(
          path: row['path'] as String,
          size: row['size'] as int,
          mtimeMs: row['mtime_ms'] as int,
          audioSig: row['audio_sig'] as String,
          track: _toTrackWithOverride(
            path: row['path'] as String,
            folderPath: row['folder_path'] as String,
            title: row['title'] as String,
            artist: row['artist'] as String,
            album: row['album'] as String,
            albumArtist: row['album_artist'] as String,
            artistsJson: row['artists_json'] as String,
            durationUs: row['duration_us'] as int,
          ),
        ),
    ];

    final analysis = analyzeLibraryDuplicates(
      candidates: candidates,
      decisions: decisions,
    );
    _pendingDuplicateGroups = analysis.pendingGroups;
    _tracks = UnmodifiableListView([
      for (final item in candidates)
        if (decisions[item.path] != DuplicateDecision.hidden &&
            !analysis.autoHiddenPaths.contains(item.path))
          item.track,
    ]);

    final playlistRows = _db.select(
      'SELECT id, name, created_at, updated_at FROM user_playlist ORDER BY created_at ASC, name ASC',
    );
    final tracksByPlaylist = <String, List<String>>{};
    final playlistTrackRows = _db.select(
      'SELECT playlist_id, track_key FROM user_playlist_track ORDER BY playlist_id ASC, position ASC, added_at ASC',
    );
    for (final row in playlistTrackRows) {
      final pid = row['playlist_id'] as String;
      (tracksByPlaylist[pid] ??= <String>[]).add(row['track_key'] as String);
    }
    _userPlaylists = UnmodifiableListView([
      for (final row in playlistRows)
        UserPlaylist(
          id: row['id'] as String,
          name: row['name'] as String,
          trackKeys: UnmodifiableListView(
            tracksByPlaylist[row['id'] as String] ?? const <String>[],
          ),
          createdAtMs: row['created_at'] as int,
          updatedAtMs: row['updated_at'] as int,
        ),
    ]);
  }

  /// Creates a persistent user playlist and optionally seeds it with [initialTrackKey].
  UserPlaylist? createPlaylist(String rawName, {String? initialTrackKey}) {
    if (_disposed) return null;
    final name = rawName.trim();
    if (name.isEmpty) return null;
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = 'pl_${now}_${_playlistSeq++}';
    _db.execute('BEGIN');
    try {
      _db.execute(
        'INSERT INTO user_playlist (id, name, created_at, updated_at) VALUES (?, ?, ?, ?)',
        [id, name, now, now],
      );
      if (initialTrackKey != null && initialTrackKey.isNotEmpty) {
        _db.execute(
          'INSERT OR IGNORE INTO user_playlist_track (playlist_id, track_key, position, added_at) VALUES (?, ?, 0, ?)',
          [id, initialTrackKey, now],
        );
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    _reloadFromDb();
    notifyListeners();
    return _userPlaylists.where((p) => p.id == id).firstOrNull;
  }

  void renamePlaylist(String playlistId, String rawName) {
    if (_disposed) return;
    final name = rawName.trim();
    if (name.isEmpty) return;
    _db.execute(
      'UPDATE user_playlist SET name = ?, updated_at = ? WHERE id = ?',
      [name, DateTime.now().millisecondsSinceEpoch, playlistId],
    );
    _reloadFromDb();
    notifyListeners();
  }

  void deletePlaylist(String playlistId) {
    if (_disposed) return;
    _db.execute('DELETE FROM user_playlist WHERE id = ?', [playlistId]);
    _reloadFromDb();
    notifyListeners();
  }

  void addTracksToPlaylist(String playlistId, Iterable<String> trackKeys) {
    if (_disposed) return;
    final keys = [
      for (final k in trackKeys)
        if (k.isNotEmpty) k,
    ];
    if (keys.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final maxPosRow = _db.select(
      'SELECT COALESCE(MAX(position), -1) AS max_pos FROM user_playlist_track WHERE playlist_id = ?',
      [playlistId],
    );
    var nextPos = (maxPosRow.first['max_pos'] as int) + 1;
    _db.execute('BEGIN');
    try {
      final insert = _db.prepare('''
        INSERT OR IGNORE INTO user_playlist_track (playlist_id, track_key, position, added_at)
        VALUES (?, ?, ?, ?)
      ''');
      try {
        for (final key in keys) {
          insert.execute([playlistId, key, nextPos++, now]);
        }
      } finally {
        insert.dispose();
      }
      _db.execute('UPDATE user_playlist SET updated_at = ? WHERE id = ?', [
        now,
        playlistId,
      ]);
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    _reloadFromDb();
    notifyListeners();
  }

  void removeTrackFromPlaylist(String playlistId, String trackKey) {
    if (_disposed) return;
    _db.execute(
      'DELETE FROM user_playlist_track WHERE playlist_id = ? AND track_key = ?',
      [playlistId, trackKey],
    );
    _db.execute('UPDATE user_playlist SET updated_at = ? WHERE id = ?', [
      DateTime.now().millisecondsSinceEpoch,
      playlistId,
    ]);
    _reloadFromDb();
    notifyListeners();
  }

  /// Marks every candidate in [group] as intentionally kept in the library.
  void keepDuplicateGroup(DuplicateGroup group) {
    if (_disposed) return;
    _saveDuplicateDecisions(group.groupKey, {
      for (final item in group.candidates) item.path: DuplicateDecision.keep,
    });
  }

  /// Keeps [keepPath] visible and hides all other candidates in [group] from Sone.
  void keepOnlyDuplicateCandidate(DuplicateGroup group, String keepPath) {
    if (_disposed) return;
    _saveDuplicateDecisions(group.groupKey, {
      for (final item in group.candidates)
        item.path: item.path == keepPath
            ? DuplicateDecision.keep
            : DuplicateDecision.hidden,
    });
  }

  void _saveDuplicateDecisions(
    String groupKey,
    Map<String, DuplicateDecision> entries,
  ) {
    if (entries.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _db.execute('BEGIN');
    try {
      final stmt = _db.prepare('''
        INSERT INTO local_duplicate_decision (path, group_key, decision, updated_at)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(path) DO UPDATE SET
          group_key = excluded.group_key,
          decision = excluded.decision,
          updated_at = excluded.updated_at
      ''');
      try {
        for (final entry in entries.entries) {
          stmt.execute([
            entry.key,
            groupKey,
            entry.value == DuplicateDecision.hidden ? 'hidden' : 'keep',
            now,
          ]);
        }
      } finally {
        stmt.dispose();
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    _reloadFromDb();
    notifyListeners();
  }

  Track _toTrackWithOverride({
    required String path,
    required String folderPath,
    required String title,
    required String artist,
    required String album,
    required String albumArtist,
    required String artistsJson,
    required int durationUs,
  }) {
    final override = _trackOverrides[path];
    final effectiveArtist = override != null ? override.artist : artist;
    final artists = override != null && override.artist != artist
        ? const <String>[]
        : _decodeArtistsJson(artistsJson);
    return _toTrack(
      path: path,
      folderPath: folderPath,
      title: override != null && override.title.isNotEmpty
          ? override.title
          : title,
      artist: effectiveArtist,
      album: album,
      albumArtist: override != null && override.artist != artist
          ? ''
          : albumArtist,
      artists: artists,
      durationUs: durationUs,
    );
  }

  static String _encodeArtistsJson(List<String> artists) =>
      artists.length > 1 ? jsonEncode(artists) : '';

  static List<String> _decodeArtistsJson(String raw) {
    if (raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return List.unmodifiable([
          for (final item in decoded)
            if (item is String && item.isNotEmpty) item,
        ]);
      }
    } catch (_) {}
    return const [];
  }

  static Track _toTrack({
    required String path,
    required String folderPath,
    required String title,
    required String artist,
    required String album,
    String albumArtist = '',
    List<String> artists = const [],
    required int durationUs,
  }) {
    return Track(
      chatId: -_stableHash53(folderPath),
      messageId: _stableHash53(path),
      title: title,
      artist: artist,
      album: album,
      albumArtist: albumArtist,
      artists: artists,
      duration: Duration(microseconds: durationUs < 0 ? 0 : durationUs),
      localPath: path,
      sourceKey: 'local:$folderPath',
    );
  }

  /// 53-bit positive non-zero FNV-1a hash safe for JS/Dart int and D-Bus paths.
  static int _stableHash53(String input) {
    var hash = 0x811c9dc5;
    for (final unit in input.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x1FFFFFFFFFFFFF;
    }
    return hash == 0 ? 1 : hash;
  }

  static String? defaultDownloadsDirectoryPath({
    Map<String, String>? environment,
  }) {
    final env = environment ?? Platform.environment;
    final home = _homeDirectory(env);
    if (home == null) return null;
    final musicDir = Directory(_join(home, 'Music'));
    if (musicDir.existsSync()) {
      return _join(musicDir.path, 'Sone Downloads');
    }
    return _join(_join(home, 'Downloads'), 'Sone Downloads');
  }

  /// Registers [folderPath] if needed and immediately indexes [filePath]
  /// without waiting for a full folder rescan.
  Future<Track?> importExternalTrack(
    String rawFilePath, {
    required String folderPath,
    String folderLabel = 'Sone Downloads',
    String? fallbackTitle,
    String? fallbackArtist,
    Duration? fallbackDuration,
  }) async {
    if (_disposed) return null;
    final file = File(rawFilePath).absolute;
    final FileStat stat;
    try {
      stat = await file.stat();
    } on FileSystemException {
      return null;
    }
    if (stat.type != FileSystemEntityType.file || _disposed) return null;

    final normalizedFolder = _normalizeFolderPath(folderPath);
    final label = folderLabel.trim().isEmpty
        ? _folderBasename(normalizedFolder)
        : folderLabel.trim();

    final meta = identical(_readMetadata, readAudioMetadata)
        ? await readAudioMetadata(file.path, filenameFallback: false)
        : await _readMetadata(file.path);
    if (_disposed) return null;
    final audioSig = stat.size >= 256
        ? await computeAudioContentSignature(file.path)
        : '';
    if (_disposed) return null;

    final fileStemTitle = file.uri.pathSegments.last.replaceFirst(
      RegExp(r'\.[^.]+$'),
      '',
    );
    final resolvedTitle = (fallbackTitle ?? '').trim().isNotEmpty
        ? fallbackTitle!.trim()
        : meta.title.trim().isNotEmpty
        ? meta.title.trim()
        : fileStemTitle;
    final resolvedArtist = (fallbackArtist ?? '').trim().isNotEmpty
        ? fallbackArtist!.trim()
        : meta.artist.trim();
    final resolvedArtists = resolvedArtist.isEmpty
        ? const <String>[]
        : (resolvedArtist == meta.artist.trim() && meta.artists.isNotEmpty)
        ? meta.artists
        : <String>[resolvedArtist];
    final resolvedDuration = meta.duration > Duration.zero
        ? meta.duration
        : (fallbackDuration ?? Duration.zero);

    _db.execute('BEGIN');
    try {
      _db.execute(
        '''
        INSERT INTO local_folder (path, label, added_at) VALUES (?, ?, ?)
        ON CONFLICT(path) DO UPDATE SET label = excluded.label
        ''',
        [normalizedFolder, label, DateTime.now().millisecondsSinceEpoch],
      );
      _db.execute('DELETE FROM local_removed_track WHERE path = ?', [
        file.path,
      ]);
      _db.execute(
        '''
        INSERT INTO local_track (
          path, folder_path, mtime_ms, size, title, artist, album,
          album_artist, artists_json, duration_us, audio_sig,
          duration_revision, metadata_revision
        )
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(path) DO UPDATE SET
          folder_path = excluded.folder_path,
          mtime_ms = excluded.mtime_ms,
          size = excluded.size,
          title = excluded.title,
          artist = excluded.artist,
          album = excluded.album,
          album_artist = excluded.album_artist,
          artists_json = excluded.artists_json,
          duration_us = excluded.duration_us,
          audio_sig = excluded.audio_sig,
          duration_revision = excluded.duration_revision,
          metadata_revision = excluded.metadata_revision
        ''',
        [
          file.path,
          normalizedFolder,
          stat.modified.millisecondsSinceEpoch,
          stat.size,
          resolvedTitle,
          resolvedArtist,
          meta.album,
          meta.albumArtist,
          _encodeArtistsJson(resolvedArtists),
          resolvedDuration.inMicroseconds,
          audioSig,
          _durationRevision,
          _metadataRevision,
        ],
      );
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }

    _removedPaths.remove(file.path);
    _generation++;
    _reloadFromDb();
    notifyListeners();
    return trackForPath(file.path);
  }

  Future<bool> addFolder(String rawPath, {String? label}) async {
    if (_disposed) return false;
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) return false;
    final dir = Directory(trimmed);
    if (!await dir.exists() || _disposed) return false;
    if (isTransferredFolder(await dir.resolveSymbolicLinks()) || _disposed) {
      return false;
    }
    final normalized = _normalizeFolderPath(dir.path);
    final folderLabel = (label ?? _folderBasename(normalized)).trim();

    _db.execute(
      '''
      INSERT INTO local_folder (path, label, added_at) VALUES (?, ?, ?)
      ON CONFLICT(path) DO UPDATE SET label = excluded.label
      ''',
      [
        normalized,
        folderLabel.isEmpty ? normalized : folderLabel,
        DateTime.now().millisecondsSinceEpoch,
      ],
    );
    _generation++;
    _reloadFromDb();
    notifyListeners();
    unawaited(rescan(restoreRemoved: false));
    return true;
  }

  Future<void> removeFolder(String folderPath) async {
    if (_disposed) return;
    final normalized = _normalizeFolderPath(folderPath);
    if (isTransferredFolder(normalized)) return;
    final removedRows = _db.select(
      'SELECT path FROM local_track WHERE folder_path = ?',
      [normalized],
    );
    _db.execute(
      'DELETE FROM local_embedded_art WHERE path IN (SELECT path FROM local_track WHERE folder_path = ?)',
      [normalized],
    );
    _db.execute(
      'DELETE FROM local_track_override WHERE path IN (SELECT path FROM local_track WHERE folder_path = ?)',
      [normalized],
    );
    _db.execute(
      'DELETE FROM local_duplicate_decision WHERE path IN (SELECT path FROM local_track WHERE folder_path = ?)',
      [normalized],
    );
    for (final row in removedRows) {
      final path = row['path'] as String;
      _knownEmbeddedArt.remove(path);
      final removedOverride = _trackOverrides.remove(path);
      if (removedOverride != null && removedOverride.artworkPath.isNotEmpty) {
        _deleteFileQuietly(removedOverride.artworkPath);
      }
    }
    _db.execute('DELETE FROM local_folder WHERE path = ?', [normalized]);
    _generation++;
    _reloadFromDb();
    notifyListeners();
  }

  /// Removes catalog entries only. Files, artwork, overrides, and playlist
  /// references remain intact; an explicit [rescan] can restore the entries.
  void removeTracks(Set<String> paths) {
    _removeCatalogRows(paths, restoreOnRescan: true);
  }

  /// Permanently deletes only indexed files that still match their scan.
  /// A platform may prompt for deletion of otherwise read-only shared files.
  Future<({int deleted, int failed})> deleteLocalFiles(
    Set<String> paths,
  ) async {
    if (_disposed || paths.isEmpty) return (deleted: 0, failed: paths.length);

    final candidates = <String, ({int size, int modifiedMs})>{};
    final select = _db.prepare(
      'SELECT size, mtime_ms FROM local_track WHERE path = ?',
    );
    try {
      for (final path in paths) {
        final rows = select.select([path]);
        if (rows.isEmpty) continue;
        final row = rows.first;
        candidates[path] = (
          size: row['size'] as int,
          modifiedMs: row['mtime_ms'] as int,
        );
      }
    } finally {
      select.dispose();
    }

    final deleted = <String>{};
    final needsPermission = <String>{};
    for (final entry in candidates.entries) {
      if (_disposed) break;
      final path = entry.key;
      try {
        if (await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.file) {
          continue;
        }
        final file = File(path);
        final stat = await file.stat();
        if (_disposed ||
            stat.size != entry.value.size ||
            stat.modified.millisecondsSinceEpoch != entry.value.modifiedMs) {
          continue;
        }
        try {
          await file.delete();
          deleted.add(path);
        } on FileSystemException {
          if (_deleteSharedFiles != null) needsPermission.add(path);
        }
      } on FileSystemException {
        // Do not delete or request permission for an unverified file.
        continue;
      }
    }
    final deleteSharedFiles = _deleteSharedFiles;
    if (!_disposed && deleteSharedFiles != null && needsPermission.isNotEmpty) {
      final platformDeleted = await deleteSharedFiles(needsPermission);
      deleted.addAll(platformDeleted.where(needsPermission.contains));
    }
    _removeCatalogRows(deleted, restoreOnRescan: false);
    return (deleted: deleted.length, failed: paths.length - deleted.length);
  }

  void _removeCatalogRows(Set<String> paths, {required bool restoreOnRescan}) {
    if (_disposed || paths.isEmpty) return;
    final removed = <String>{};
    _db.execute('BEGIN');
    try {
      final updateExclusion = restoreOnRescan
          ? _db.prepare('''
              INSERT OR IGNORE INTO local_removed_track (path)
              SELECT path FROM local_track WHERE path = ?
            ''')
          : _db.prepare('DELETE FROM local_removed_track WHERE path = ?');
      final removeManaged = restoreOnRescan
          ? null
          : _db.prepare('DELETE FROM local_transfer_media WHERE path = ?');
      final remove = _db.prepare('DELETE FROM local_track WHERE path = ?');
      try {
        for (final path in paths) {
          updateExclusion.execute([path]);
          removeManaged?.execute([path]);
          remove.execute([path]);
          if (_db.updatedRows > 0) removed.add(path);
        }
      } finally {
        updateExclusion.dispose();
        removeManaged?.dispose();
        remove.dispose();
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    if (restoreOnRescan) {
      if (removed.isEmpty) return;
      _removedPaths.addAll(removed);
    } else {
      _removedPaths.removeAll(paths);
    }
    _generation++;
    _reloadFromDb();
    notifyListeners();
  }

  void updateDurationIfUnknown(String path, Duration duration) {
    if (_disposed || duration <= Duration.zero) return;
    _db.execute(
      'UPDATE local_track SET duration_us = ? WHERE path = ? AND duration_us <= 0',
      [duration.inMicroseconds, path],
    );
    final index = _tracks.indexWhere((track) => track.localPath == path);
    if (index < 0 || _tracks[index].duration > Duration.zero) return;
    _reloadFromDb();
    notifyListeners();
  }

  /// Explicit scans restore removed entries; startup and background scans must
  /// pass `restoreRemoved: false` to respect persistent catalog removals.
  Future<void> rescan({bool restoreRemoved = true}) {
    if (_disposed) return Future.value();
    final barrier = _activeImport?.scanBarrier;
    if (barrier != null) {
      return barrier.then((_) => rescan(restoreRemoved: restoreRemoved));
    }
    if (restoreRemoved && _removedPaths.isNotEmpty) {
      _db.execute('DELETE FROM local_removed_track');
      _removedPaths.clear();
      _generation++;
    }
    final active = _activeScan;
    if (active != null) return active;
    final scan = _scan();
    _activeScan = scan;
    return scan.whenComplete(() {
      if (identical(_activeScan, scan)) _activeScan = null;
    });
  }

  Future<void> _scan() async {
    _scanning = true;
    _error = null;
    notifyListeners();

    try {
      int generation;
      do {
        generation = _generation;
        final folders = List<LocalFolder>.of(_folders);
        for (final folder in folders) {
          if (_disposed || generation != _generation) break;
          await _scanFolder(folder, generation);
        }
        final barrier = _activeImport?.scanBarrier;
        if (!_disposed && generation != _generation && barrier != null) {
          unawaited(barrier.then((_) => rescan(restoreRemoved: false)));
          break;
        }
      } while (!_disposed && generation != _generation);
    } catch (_) {
      if (!_disposed) {
        _error = 'Could not scan one or more local folders.';
      }
    } finally {
      if (!_disposed) {
        _scanning = false;
        _reloadFromDb();
        notifyListeners();
      }
    }
  }

  Future<void> _scanFolder(LocalFolder folder, int generation) async {
    final dir = Directory(folder.path);
    if (!await dir.exists() || _disposed || generation != _generation) return;

    final cachedRows = _db.select(
      'SELECT path, folder_path, mtime_ms, size, title, artist, album, duration_us, audio_sig, duration_revision, metadata_revision FROM local_track WHERE folder_path = ?',
      [folder.path],
    );
    final cachedByPath = <String, _CachedEntry>{
      for (final row in cachedRows)
        row['path'] as String: _CachedEntry(
          path: row['path'] as String,
          folderPath: row['folder_path'] as String,
          mtimeMs: row['mtime_ms'] as int,
          size: row['size'] as int,
          title: row['title'] as String,
          artist: row['artist'] as String,
          album: row['album'] as String,
          durationUs: row['duration_us'] as int,
          durationRevision: row['duration_revision'] as int,
          metadataRevision: row['metadata_revision'] as int,
          audioSig: row['audio_sig'] as String,
        ),
    };

    final seenPaths = <String>{};
    final toUpsert = <_CachedEntry>[];
    final toBackfillSig = <({String path, String sig})>[];
    final toRefreshDuration = <({String path, int durationUs})>[];
    final toRefreshMetadata = <({String path, AudioMetadata metadata})>[];
    final managedPath = _transferredMusicDir.path;
    final isManaged = isTransferredFolder(folder.path);
    final paths = isManaged
        ? _walkTransferredFiles()
        : _walkAudioFiles(dir, skipDirectory: managedPath);

    await for (final path in paths) {
      if (_disposed || generation != _generation) return;
      if (_removedPaths.contains(path)) continue;
      seenPaths.add(path);
      final FileStat stat;
      try {
        stat = await File(path).stat();
      } on FileSystemException {
        continue;
      }
      if (stat.type != FileSystemEntityType.file) continue;
      final mtime = stat.modified.millisecondsSinceEpoch;
      final size = stat.size;
      final existing = cachedByPath[path];
      if (existing != null &&
          existing.mtimeMs == mtime &&
          existing.size == size) {
        final refreshDuration =
            existing.durationRevision < _durationRevision &&
            (existing.durationRevision == 0 || existing.durationUs <= 0);
        final refreshMetadata = existing.metadataRevision < _metadataRevision;
        if (refreshDuration || refreshMetadata) {
          final meta = await _readMetadata(path);
          if (_disposed || generation != _generation) return;
          if (refreshMetadata) {
            toRefreshMetadata.add((path: path, metadata: meta));
          }
          if (refreshDuration && meta.duration > Duration.zero) {
            toRefreshDuration.add((
              path: path,
              durationUs: meta.duration.inMicroseconds,
            ));
          }
        }
        if (existing.audioSig.isEmpty && size >= 256) {
          final sig = await computeAudioContentSignature(path);
          if (_disposed || generation != _generation) return;
          if (sig.isNotEmpty) {
            toBackfillSig.add((path: path, sig: sig));
          }
        }
        continue;
      }
      final meta = await _readMetadata(path);
      if (_disposed || generation != _generation) return;
      final audioSig = size >= 256
          ? await computeAudioContentSignature(path)
          : '';
      if (_disposed || generation != _generation) return;
      toUpsert.add(
        _CachedEntry(
          path: path,
          folderPath: folder.path,
          mtimeMs: mtime,
          size: size,
          title: meta.title,
          artist: meta.artist,
          album: meta.album,
          albumArtist: meta.albumArtist,
          artistsJson: _encodeArtistsJson(meta.artists),
          durationUs: meta.duration.inMicroseconds,
          durationRevision: _durationRevision,
          metadataRevision: _metadataRevision,
          audioSig: audioSig,
        ),
      );
    }

    final toDelete = [
      for (final existingPath in cachedByPath.keys)
        if (!seenPaths.contains(existingPath)) existingPath,
    ];

    if (_disposed || generation != _generation) return;
    if (toUpsert.isEmpty &&
        toDelete.isEmpty &&
        toBackfillSig.isEmpty &&
        toRefreshMetadata.isEmpty &&
        toRefreshDuration.isEmpty) {
      return;
    }

    _db.execute('BEGIN');
    try {
      if (toUpsert.isNotEmpty) {
        final upsert = _db.prepare('''
          INSERT INTO local_track (path, folder_path, mtime_ms, size, title, artist, album, album_artist, artists_json, duration_us, audio_sig, duration_revision, metadata_revision)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(path) DO UPDATE SET
            folder_path = excluded.folder_path,
            mtime_ms = excluded.mtime_ms,
            size = excluded.size,
            title = excluded.title,
            artist = excluded.artist,
            album = excluded.album,
            album_artist = excluded.album_artist,
            artists_json = excluded.artists_json,
            duration_us = excluded.duration_us,
            audio_sig = excluded.audio_sig,
            duration_revision = excluded.duration_revision,
            metadata_revision = excluded.metadata_revision
        ''');
        try {
          for (final item in toUpsert) {
            upsert.execute([
              item.path,
              item.folderPath,
              item.mtimeMs,
              item.size,
              item.title,
              item.artist,
              item.album,
              item.albumArtist,
              item.artistsJson,
              item.durationUs,
              item.audioSig,
              item.durationRevision,
              item.metadataRevision,
            ]);
          }
        } finally {
          upsert.dispose();
        }
      }
      if (toRefreshMetadata.isNotEmpty) {
        final refresh = _db.prepare(
          'UPDATE local_track SET title = ?, artist = ?, album = ?, album_artist = ?, artists_json = ?, metadata_revision = ? WHERE path = ?',
        );
        try {
          for (final item in toRefreshMetadata) {
            refresh.execute([
              item.metadata.title,
              item.metadata.artist,
              item.metadata.album,
              item.metadata.albumArtist,
              _encodeArtistsJson(item.metadata.artists),
              _metadataRevision,
              item.path,
            ]);
          }
        } finally {
          refresh.dispose();
        }
      }
      if (toRefreshDuration.isNotEmpty) {
        final refresh = _db.prepare(
          'UPDATE local_track SET duration_us = ?, duration_revision = ? WHERE path = ?',
        );
        try {
          for (final item in toRefreshDuration) {
            refresh.execute([item.durationUs, _durationRevision, item.path]);
          }
        } finally {
          refresh.dispose();
        }
      }
      if (toBackfillSig.isNotEmpty) {
        final backfill = _db.prepare(
          'UPDATE local_track SET audio_sig = ? WHERE path = ?',
        );
        try {
          for (final item in toBackfillSig) {
            backfill.execute([item.sig, item.path]);
          }
        } finally {
          backfill.dispose();
        }
      }
      if (toDelete.isNotEmpty) {
        final remove = _db.prepare('DELETE FROM local_track WHERE path = ?');
        final removeDecision = _db.prepare(
          'DELETE FROM local_duplicate_decision WHERE path = ?',
        );
        try {
          for (final path in toDelete) {
            remove.execute([path]);
            removeDecision.execute([path]);
          }
        } finally {
          remove.dispose();
          removeDecision.dispose();
        }
      }
      final resetEmbedded = _db.prepare(
        'DELETE FROM local_embedded_art WHERE path = ?',
      );
      try {
        for (final item in toUpsert) {
          resetEmbedded.execute([item.path]);
        }
        for (final path in toDelete) {
          resetEmbedded.execute([path]);
        }
      } finally {
        resetEmbedded.dispose();
      }
      _db.execute('COMMIT');
      for (final item in toUpsert) {
        _knownEmbeddedArt.remove(item.path);
      }
      for (final path in toDelete) {
        _knownEmbeddedArt.remove(path);
      }
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }

    if (!_disposed && generation == _generation) {
      _reloadFromDb();
      notifyListeners();
    }
  }

  // Only committed managed files are discoverable, including entries removed
  // from the catalog until the next explicit rescan.
  Stream<String> _walkTransferredFiles() async* {
    final paths = _db.select('SELECT path FROM local_transfer_media');
    for (final row in paths) {
      if (_disposed) return;
      final path = row['path'] as String;
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.file) {
        yield path;
      }
    }
  }

  static Stream<String> _walkAudioFiles(
    Directory root, {
    required String skipDirectory,
  }) async* {
    final queue = Queue<Directory>()..add(root);
    while (queue.isNotEmpty) {
      final current = queue.removeFirst();
      try {
        await for (final entity in current.list(followLinks: false)) {
          final name = _folderBasename(entity.path);
          if (name.startsWith('.')) continue;
          if (entity is Directory) {
            if (name == _transferDirectoryName &&
                _normalizeFolderPath(await entity.resolveSymbolicLinks()) ==
                    skipDirectory) {
              continue;
            }
            queue.add(entity);
          } else if (entity is File && isSupportedAudioPath(entity.path)) {
            yield entity.path;
          }
        }
      } on FileSystemException {
        // Ignore unreadable subdirectories while continuing the scan.
      }
    }
  }

  Future<void> close() async {
    if (_disposed) return;
    _disposed = true;
    _generation++;
    await _activeScan?.catchError((Object _) {});
    await _activeImport?.cancel();
    _remoteArtwork.dispose();
    _remoteLyrics.dispose();
    _db.dispose();
    super.dispose();
  }
}
