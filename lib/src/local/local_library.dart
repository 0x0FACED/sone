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
import '../playback.dart' show RepeatMode;
import '../playback_rate.dart';
import '../transfer/lan_sync.dart';
import '../transfer/lan_sync_oplog.dart';
import 'audio_metadata.dart';
import 'duplicate_detector.dart';
import 'remote_artwork.dart';
import 'remote_lyrics.dart';

export 'duplicate_detector.dart'
    show DuplicateCandidate, DuplicateDecision, DuplicateGroup;

part 'library_transfer_archive.dart';
part 'library_transfer_migration.dart';
part 'library_transfer_storage.dart';

enum HiddenLocalFileKind { duplicate, removed }

@immutable
final class HiddenLocalFile {
  const HiddenLocalFile({
    required this.path,
    required this.folderPath,
    required this.title,
    required this.artist,
    required this.sizeBytes,
    required this.kind,
    required this.existsOnDisk,
  });

  final String path;
  final String folderPath;
  final String title;
  final String artist;
  final int sizeBytes;
  final HiddenLocalFileKind kind;
  final bool existsOnDisk;

  String get fileName {
    final slash = path.lastIndexOf(Platform.pathSeparator);
    final unixSlash = path.lastIndexOf('/');
    final index = slash > unixSlash ? slash : unixSlash;
    if (index < 0 || index + 1 >= path.length) return path;
    return path.substring(index + 1);
  }

  String get displayTitle => title.trim().isNotEmpty ? title.trim() : fileName;
}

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
      final standardDir = _join(
        _join(_join(home, 'Library'), 'Application Support'),
        'sone',
      );
      final standardPath = _join(standardDir, 'local.sqlite');
      if (environment == null && !File(standardPath).existsSync()) {
        migrateLegacyMacSandboxDataIfNeeded(home);
      }
      if (File(standardPath).existsSync()) return standardPath;
      if (environment == null) {
        final legacyPath = _join(
          _join(
            _join(
              _join(
                _join(
                  _join(_join(home, 'Library'), 'Containers'),
                  'dev.sone.sone',
                ),
                'Data',
              ),
              'Library',
            ),
            'Application Support',
          ),
          'sone/local.sqlite',
        );
        if (File(legacyPath).existsSync()) return legacyPath;
      }
      return standardPath;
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

/// Copies the library/settings directory from the old macOS App Sandbox
/// container into the normal Application Support location on first launch of
/// the unsandboxed build. Existing destination files are never overwritten.
@visibleForTesting
void migrateLegacyMacSandboxDataIfNeeded(String home) {
  if (home.isEmpty) return;
  String pathOf(List<String> parts) =>
      parts.fold(home, (current, part) => _join(current, part));
  final targetDir = Directory(
    pathOf(['Library', 'Application Support', 'sone']),
  );
  final targetDb = File(_join(targetDir.path, 'local.sqlite'));
  if (targetDb.existsSync()) return;
  final legacyDir = Directory(
    pathOf([
      'Library',
      'Containers',
      'dev.sone.sone',
      'Data',
      'Library',
      'Application Support',
      'sone',
    ]),
  );
  if (!legacyDir.existsSync()) return;
  try {
    targetDir.createSync(recursive: true);
    final legacyPrefixLength = legacyDir.path.length;
    for (final entity in legacyDir.listSync(
      recursive: true,
      followLinks: false,
    )) {
      final relative = entity.path.substring(legacyPrefixLength);
      if (relative.isEmpty) continue;
      final destinationPath = '${targetDir.path}$relative';
      if (entity is Directory) {
        Directory(destinationPath).createSync(recursive: true);
      } else if (entity is File) {
        final destination = File(destinationPath);
        if (destination.existsSync()) continue;
        destination.parent.createSync(recursive: true);
        entity.copySync(destinationPath);
      }
    }
  } on FileSystemException {
    // Fall back to the legacy path in defaultLocalDatabasePath when copying
    // the database is not possible.
  }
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

// Old transfers used the staging nonce and index as the on-disk basename.
// A user's title merely starting with "sone-transfer-" isn't a fallback.
final _transferPlaceholder = RegExp(r'^sone-transfer-[a-zA-Z0-9]{6}-[0-9]+$');

bool _isTransferPlaceholder(String title) =>
    title.startsWith('sone-transfer-') && _transferPlaceholder.hasMatch(title);

bool _needsTransferMetadata(String path, String title, String artist) =>
    artist.isEmpty && _isTransferFilename(path, title);

bool _isTransferFilename(String path, String title) {
  if (!_isTransferPlaceholder(title)) return false;
  final fileName = _folderBasename(path);
  final dot = fileName.lastIndexOf('.');
  return dot == title.length && fileName.startsWith(title);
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
    _repairMacTransferPaths(_db, _transferredMusicDir);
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
    _queueLegacyCoverEdits();
    _queueLegacyTextEdits();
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
      // Artwork warmup, scans and LAN sync can reach the catalog from separate
      // async flows and concurrent app instances. Wait for the writer lock and
      // allow readers to proceed while another connection writes.
      db.execute('PRAGMA busy_timeout = 10000');
      db.select('PRAGMA journal_mode = WAL');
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
  late final String? _legacyTransferDir = _legacyMacTransferPath(
    _transferredMusicDir,
  );
  late final RemoteArtworkStore _remoteArtwork;
  late final RemoteLyricsStore _remoteLyrics;
  final Map<String, bool> _knownEmbeddedArt = {};
  final Map<String, ({String title, String artist, String artworkPath})>
  _trackOverrides = {};

  final Set<String> _removedPaths = {};
  final _restoredTransferTags =
      <String, ({String sig, String title, String artist})>{};
  final Map<String, String> _audioSigByPath = {};
  Set<String> _missingTransferMetadata = const {};
  final Map<String, int> _trackSizeByPath = {};
  final Map<String, ({int size, int mtimeMs, String digest})>
  _artworkDigestCache = {};
  Set<String> _autoHiddenPaths = const {};
  Set<String> _favoritePaths = const {};
  final Set<void Function(Set<String>)> _filesDeletedListeners = {};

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
  double _playbackRate = 1.0;
  int? _duckingVolumePercent;
  bool _shuffle = false;
  RepeatMode _repeat = RepeatMode.off;
  bool _lanSyncEnabled = false;
  NetworkProxyPrefs _networkProxyPrefs = const NetworkProxyPrefs();
  double _uiScale = 1.0;
  bool _titleBarHidden = false;
  String _syncDeviceId = '';
  String _syncDisplayName = '';
  List<SyncPeer> _syncPeers = const [];
  SyncReplicationEngine? _syncEngine;
  String? _error;
  int _generation = 0;
  int _artworkRevision = 0;
  int _lyricsRevision = 0;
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
  double get playbackRate => _playbackRate;
  int? get duckingVolumePercent => _duckingVolumePercent;
  bool get shuffle => _shuffle;
  RepeatMode get repeat => _repeat;
  bool get lanSyncEnabled => _lanSyncEnabled;
  NetworkProxyPrefs get networkProxyPrefs => _networkProxyPrefs;
  double get uiScale => _uiScale;
  bool get titleBarHidden => _titleBarHidden;
  String get syncDeviceId => _syncDeviceId;
  String get syncDisplayName => _syncDisplayName;
  List<SyncPeer> get syncPeers => _syncPeers;
  SyncReplicationEngine get syncEngine => _syncEngine ??= SyncReplicationEngine(
    localDeviceId: _syncDeviceId,
    store: _SqliteSyncOpStore(_db),
    applyInTransaction: _applyRemoteSyncOpsToDb,
    onApplied: _onRemoteSyncOpsCommitted,
  );
  @override
  int get artworkRevision => _artworkRevision;

  /// Monotonic counter incremented when synced `.lrc` sidecars change.
  int get lyricsRevision => _lyricsRevision;

  /// Stable content digest of the visible local media set: audio signatures
  /// plus custom-cover content hashes. Paths and tag edits are deliberately
  /// excluded so devices with the same files in different folders converge.
  String get libraryMediaDigest {
    if (_disposed) return '0';
    final entries = <String>[];
    for (final track in _tracks) {
      final path = track.localPath;
      if (path == null) continue;
      final audioSig = _audioSigByPath[path] ?? '';
      final mediaId = audioSig.isNotEmpty
          ? audioSig
          : 'size:${_trackSizeByPath[path] ?? 0}';
      final artworkPath = _trackOverrides[path]?.artworkPath ?? '';
      final artworkDigest = artworkPath.isEmpty
          ? ''
          : _customArtworkMediaDigest(artworkPath);
      final shortHash = artworkDigest.isEmpty
          ? ''
          : artworkDigest.substring(0, 16);
      entries.add('$mediaId|$shortHash');
    }
    if (entries.isEmpty) return '0';
    entries.sort();
    final hash = sha256.convert(utf8.encode(entries.join('\n')));
    return hash.toString().substring(0, 16);
  }

  String _customArtworkMediaDigest(String path, {Uint8List? bytes}) {
    try {
      final file = File(path);
      final stat = file.statSync();
      if (stat.type != FileSystemEntityType.file) return '';
      final mtimeMs = stat.modified.millisecondsSinceEpoch;
      final cached = _artworkDigestCache[path];
      if (bytes == null &&
          cached != null &&
          cached.size == stat.size &&
          cached.mtimeMs == mtimeMs) {
        return cached.digest;
      }
      final digest = sha256.convert(bytes ?? file.readAsBytesSync()).toString();
      _artworkDigestCache[path] = (
        size: stat.size,
        mtimeMs: mtimeMs,
        digest: digest,
      );
      return digest;
    } on FileSystemException {
      return '';
    }
  }

  Set<String> get favoritePaths => _favoritePaths;

  void addFilesDeletedListener(void Function(Set<String>) listener) {
    if (!_disposed) _filesDeletedListeners.add(listener);
  }

  void removeFilesDeletedListener(void Function(Set<String>) listener) {
    _filesDeletedListeners.remove(listener);
  }

  void _notifyFilesDeleted(Set<String> paths) {
    if (_disposed || paths.isEmpty || _filesDeletedListeners.isEmpty) return;
    final copy = UnmodifiableSetView(Set<String>.of(paths));
    for (final listener in List.of(_filesDeletedListeners)) {
      listener(copy);
    }
  }

  void setFavorite(String path, bool favorite) {
    if (_disposed || _favoritePaths.contains(path) == favorite) return;
    final updated = syncEngine.store.runInTransaction(() {
      if (favorite) {
        _db.execute(
          '''
          INSERT OR IGNORE INTO local_favorite (path)
          SELECT path FROM local_track WHERE path = ?
        ''',
          [path],
        );
        if (_db.updatedRows == 0) return false;
      } else {
        _db.execute('DELETE FROM local_favorite WHERE path = ?', [path]);
        if (_db.updatedRows == 0) return false;
      }
      final audioSig = _audioSigForPath(path);
      syncEngine.recordLocal(
        kind: SyncOpKind.favorite,
        entityId: audioSig.isNotEmpty ? 'sig:$audioSig' : path,
        payload: {'value': favorite, 'path': path, 'audioSig': audioSig},
      );
      return true;
    });
    if (!updated) return;
    _favoritePaths = favorite
        ? UnmodifiableSetView({..._favoritePaths, path})
        : UnmodifiableSetView({..._favoritePaths}..remove(path));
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

  bool isTransferredFolder(String path) {
    final normalized = _normalizeFolderPath(path);
    return normalized == _transferredMusicDir.path ||
        normalized == _legacyTransferDir;
  }

  /// Ensures and returns the managed directory used for LAN-received tracks.
  Future<Directory> ensureTransferredMusicDirectory() async {
    await _transferredMusicDir.create(recursive: true);
    return _transferredMusicDir;
  }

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
    Set<String>? trackPaths,
    void Function(LibraryTransferProgress progress)? onProgress,
  }) {
    final exchange = _LibraryTransferStore(this, onProgress: onProgress)
        .exportDelta(
          favorites: favorites,
          queue: queue,
          queueIndex: queueIndex,
          positionMs: positionMs,
          trackPaths: trackPaths,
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
    bool preserveSyncState = false,
  }) => _runImport(
    (store) => store.receive(data),
    isCancelled: isCancelled,
    onProgress: onProgress,
    preserveSyncState: preserveSyncState,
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
    bool preserveSyncState = false,
  }) => _runImport(
    (store) => store.receiveDelta(head, requestBlobs),
    isCancelled: isCancelled,
    onProgress: onProgress,
    preserveSyncState: preserveSyncState,
  );

  Future<T> _runImport<T>(
    Future<T> Function(_LibraryTransferStore store) action, {
    bool Function()? isCancelled,
    void Function(LibraryTransferProgress progress)? onProgress,
    bool preserveSyncState = false,
  }) async {
    if (_disposed) throw StateError('The local library is closed.');
    if (_activeImport != null) {
      throw StateError('A library import is already in progress.');
    }
    final transfer = _activeImport = _LibraryTransferStore(
      this,
      isCancelled: isCancelled,
      onProgress: onProgress,
      preserveSyncState: preserveSyncState,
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
    _queueLegacyTextEdits();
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

  /// Whether [path] has persisted title, artist, or custom artwork overrides.
  bool hasTrackOverride(String path) => _trackOverrides.containsKey(path);

  /// Whether the user explicitly cleared custom/embedded cover art for [path].
  bool isCoverCleared(String path) {
    if (_disposed) return false;
    final override = _trackOverrides[path];
    if (override != null && override.artworkPath.isNotEmpty) return false;
    final sig = _audioSigByPath[path] ?? '';
    return sig.isNotEmpty && _coverHash(sig) == '';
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

  void _deleteUnusedCovers(Iterable<String> paths) {
    for (final path in paths) {
      if (File(path).parent.absolute.path == _customArtworkDir.absolute.path &&
          _db.select(
            'SELECT 1 FROM local_track_override WHERE artwork_path = ? LIMIT 1',
            [path],
          ).isEmpty) {
        _artworkDigestCache.remove(path);
        _deleteFileQuietly(path);
      }
    }
  }

  void _refreshClearedCovers(Set<String> oldArt) {
    if (oldArt.isEmpty) return;
    _reloadPreferences();
    _artworkRevision++;
    _deleteUnusedCovers(oldArt);
  }

  // Keep the existing track_meta wire kind so older peers advance their
  // contiguous vectors. A separate entity lets a rename and a cover edit win
  // independently. Only the digest travels in the log, never the image.
  String? _coverHash(String audioSig) {
    if (audioSig.isEmpty) return null;
    final entry = syncEngine.stateFor(
      SyncOpKind.trackMeta,
      'art:sig:$audioSig',
    );
    final hash = entry?.payload['artworkHash'];
    return hash is String ? hash : null;
  }

  void _recordCoverEdit(String audioSig, String hash) {
    if (audioSig.isEmpty) return;
    syncEngine.recordLocal(
      kind: SyncOpKind.trackMeta,
      entityId: 'art:sig:$audioSig',
      payload: {'audioSig': audioSig, 'artworkHash': hash},
    );
  }

  ({String lrc, String hash})? _lrcState(String audioSig) {
    if (audioSig.isEmpty) return null;
    final entry = syncEngine.stateFor(
      SyncOpKind.trackMeta,
      'lrc:sig:$audioSig',
    );
    final lrc = entry?.payload['lrc'];
    final hash = entry?.payload['lrcHash'];
    if (lrc is String && hash is String) {
      return (lrc: lrc, hash: hash);
    }
    return null;
  }

  /// Returns the synced `.lrc` content for [audioPath], if available in LAN LWW state.
  String? readSyncedLrc(String audioPath) {
    if (_disposed || audioPath.isEmpty) return null;
    final sig = _audioSigByPath[audioPath] ?? _audioSigForPath(audioPath);
    final state = _lrcState(sig);
    if (state == null || state.lrc.isEmpty) return null;
    return state.lrc;
  }

  /// Saves [lrcContent] to the adjacent `.lrc` file (best-effort) and
  /// replicates it across paired LAN peers.
  Future<bool> saveSidecarLyrics(String audioPath, String lrcContent) async {
    if (_disposed || audioPath.isEmpty || lrcContent.isEmpty) return false;
    final bytes = utf8.encode(lrcContent);
    if (bytes.length > 512 * 1024) return false;
    if (parseLrc(lrcContent, source: LyricsSource.sidecar) == null) {
      return false;
    }
    final audioSig = _audioSigForPath(audioPath);
    final hash = sha256.convert(bytes).toString();
    if (audioSig.isNotEmpty) {
      syncEngine.store.runInTransaction(() {
        syncEngine.recordLocal(
          kind: SyncOpKind.trackMeta,
          entityId: 'lrc:sig:$audioSig',
          payload: {'audioSig': audioSig, 'lrc': lrcContent, 'lrcHash': hash},
        );
      });
    }
    final wrote = writeSidecarLrcSync(audioPath, lrcContent);
    _lyricsRevision++;
    notifyListeners();
    return wrote || audioSig.isNotEmpty;
  }

  void _applyWinningSyncedLrcForPaths(Iterable<String> paths) {
    for (final path in paths) {
      final sig = _audioSigByPath[path] ?? _audioSigForPath(path);
      if (sig.isEmpty) continue;
      final state = _lrcState(sig);
      if (state == null) continue;
      if (state.lrc.isEmpty) {
        deleteSidecarLrcSync(path);
      } else {
        final existing = readRawSidecarLrcSync(path);
        final existingHash = existing == null
            ? ''
            : sha256.convert(utf8.encode(existing)).toString();
        if (existingHash != state.hash) {
          writeSidecarLrcSync(path, state.lrc);
        }
      }
    }
  }

  void _syncLocalSidecarLrcForPaths(Iterable<String> paths) {
    final toRecord = <({String audioSig, String lrc, String hash})>[];
    final seenSigs = <String>{};
    for (final path in paths) {
      final sig = _audioSigByPath[path] ?? _audioSigForPath(path);
      if (sig.isEmpty || !seenSigs.add(sig)) continue;
      final raw = readRawSidecarLrcSync(path);
      if (raw == null) continue;
      final bytes = utf8.encode(raw);
      final hash = sha256.convert(bytes).toString();
      final existing = _lrcState(sig);
      if (existing == null || existing.hash != hash) {
        toRecord.add((audioSig: sig, lrc: raw, hash: hash));
      }
    }
    if (toRecord.isEmpty) return;
    syncEngine.store.runInTransaction(() {
      for (final item in toRecord) {
        syncEngine.recordLocal(
          kind: SyncOpKind.trackMeta,
          entityId: 'lrc:sig:${item.audioSig}',
          payload: {
            'audioSig': item.audioSig,
            'lrc': item.lrc,
            'lrcHash': item.hash,
          },
        );
      }
    });
  }

  // Pre-versioning edits could be acknowledged without installing the image.
  // Only originate repairs for our own manual edits, never received snapshots.
  void _queueLegacyCoverEdits() {
    if (!_syncPeers.any((peer) => peer.syncEnabled)) return;
    final candidates = _db.select(
      '''
      SELECT o.path, o.artwork_path, t.audio_sig
      FROM local_track_override o
      JOIN local_track t ON t.path = o.path
      JOIN sync_lww_state m ON m.kind = 'track_meta' AND m.entity_id = 'sig:' || t.audio_sig
      WHERE o.artwork_path <> '' AND t.audio_sig <> '' AND m.origin_device_id = ?
        AND NOT EXISTS (
          SELECT 1 FROM sync_lww_state a
          WHERE a.kind = 'track_meta' AND a.entity_id = 'art:sig:' || t.audio_sig
        )
    ''',
      [_syncDeviceId],
    );
    if (candidates.isEmpty) return;
    final pending = <String>[];
    final visible = {for (final track in _tracks) track.localPath};
    syncEngine.store.runInTransaction(() {
      for (final row in candidates) {
        final path = row['path'] as String;
        final art = row['artwork_path'] as String;
        final sig = row['audio_sig'] as String;
        if (!visible.contains(path) ||
            _folderBasename(art).startsWith('transfer-')) {
          continue;
        }
        final hash = _customArtworkMediaDigest(art);
        if (hash.isEmpty) continue;
        _recordCoverEdit(sig, hash);
        pending.add(path);
      }
      _enqueuePendingSyncMedia(pending);
    });
  }

  // Pre-op-log manual edits and overrides imported via one-shot transfers sit
  // in local_track_override without a sync_lww_state entry. Record them once
  // when sync is active so paired peers receive normalized titles and artists.
  void _queueLegacyTextEdits() {
    if (_disposed || !_syncPeers.any((peer) => peer.syncEnabled)) return;
    final candidates = _db.select('''
      SELECT o.path, o.title, o.artist, t.audio_sig
      FROM local_track_override o
      JOIN local_track t ON t.path = o.path
      WHERE t.audio_sig <> ''
        AND (o.title <> t.title OR o.artist <> t.artist)
        AND NOT EXISTS (
          SELECT 1 FROM sync_lww_state m
          WHERE m.kind = 'track_meta' AND m.entity_id = 'sig:' || t.audio_sig
        )
    ''');
    if (candidates.isEmpty) return;
    final visible = {for (final track in _tracks) track.localPath};
    final seenSigs = <String>{};
    syncEngine.store.runInTransaction(() {
      for (final row in candidates) {
        final path = row['path'] as String;
        final sig = row['audio_sig'] as String;
        if (!visible.contains(path) || !seenSigs.add(sig)) continue;
        syncEngine.recordLocal(
          kind: SyncOpKind.trackMeta,
          entityId: 'sig:$sig',
          payload: {
            'title': (row['title'] as String).trim(),
            'artist': (row['artist'] as String).trim(),
            'path': path,
            'audioSig': sig,
          },
        );
      }
    });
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
    final coverEdited = newArtPath != null || clearArtwork;
    final current = coverEdited ? trackForPath(path) : null;
    final coverHash = newArtPath == null
        ? ''
        : _customArtworkMediaDigest(newArtPath, bytes: artworkBytes);
    if (newArtPath != null && coverHash.isEmpty) {
      throw FileSystemException('Could not read the saved cover.', newArtPath);
    }
    syncEngine.store.runInTransaction(() {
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
      final audioSig = _audioSigForPath(path);
      if (!coverEdited ||
          current?.title != normalizedTitle ||
          current?.artist != normalizedArtist) {
        syncEngine.recordLocal(
          kind: SyncOpKind.trackMeta,
          entityId: audioSig.isNotEmpty ? 'sig:$audioSig' : path,
          payload: {
            'title': normalizedTitle,
            'artist': normalizedArtist,
            'path': path,
            'audioSig': audioSig,
          },
        );
      }
      if (coverEdited) {
        _recordCoverEdit(audioSig, coverHash);
        if (newArtPath != null) _enqueuePendingSyncMedia([path]);
      }
    });
    _trackOverrides[path] = (
      title: normalizedTitle,
      artist: normalizedArtist,
      artworkPath: nextArtPath,
    );
    if (previousArtPath.isNotEmpty && previousArtPath != nextArtPath) {
      _deleteUnusedCovers([previousArtPath]);
    }
    if (coverEdited) {
      _artworkRevision++;
    }
    _reloadFromDb();
    notifyListeners();
  }

  /// Only visible, managed legacy files with the exact on-disk fallback.
  Set<String> get missingTransferMetadata => _missingTransferMetadata;

  Map<String, ({String title, String artist})> lookupTrackMetadata(
    Set<String> signatures,
  ) {
    if (_disposed || signatures.isEmpty) return const {};
    final result = <String, ({String title, String artist})>{};
    final ambiguous = <String>{};
    for (final track in _tracks) {
      final sig = _audioSigByPath[track.localPath];
      if (sig == null || !signatures.contains(sig) || ambiguous.contains(sig)) {
        continue;
      }
      final title = track.title.trim();
      if (!_usableTransferTitle(title)) continue;
      final tags = (title: title, artist: track.artist.trim());
      if (result.containsKey(sig) && result[sig] != tags) {
        result.remove(sig);
        ambiguous.add(sig);
      } else {
        result[sig] = tags;
      }
    }
    return result;
  }

  // Repair the base catalog only, never emit a user edit. A deletion, edit
  // or replacement may have arrived while the peer was answering.
  void repairTransferMetadata(
    Map<String, ({String title, String artist})> replies,
  ) {
    if (_disposed || replies.isEmpty || _missingTransferMetadata.isEmpty) {
      return;
    }
    var changed = false;
    syncEngine.store.runInTransaction(() {
      final update = _db.prepare('''
        UPDATE local_track SET title = ?, artist = ?
        WHERE path = ? AND audio_sig = ? AND title = ? AND artist = ''
          AND path IN (SELECT path FROM local_transfer_media)
          AND path NOT IN (SELECT path FROM local_track_override)
          AND path NOT IN (SELECT path FROM local_removed_track)
      ''');
      try {
        for (final track in _tracks) {
          final path = track.localPath!;
          final sig = _audioSigByPath[path];
          final tags = replies[sig];
          if (tags == null || !_missingTransferMetadata.contains(sig)) {
            continue;
          }
          final needsLegacy = _needsTransferMetadata(
            path,
            track.title,
            track.artist,
          );
          final needsArtistRepair =
              track.artist.trim().isEmpty && tags.artist.trim().isNotEmpty;
          if ((!needsLegacy && !needsArtistRepair) ||
              !_usableTransferTitle(tags.title)) {
            continue;
          }
          update.execute([
            tags.title.trim(),
            tags.artist.trim(),
            path,
            sig,
            track.title,
          ]);
          if (_db.updatedRows > 0) changed = true;
        }
      } finally {
        update.dispose();
      }
    });
    if (changed) {
      _generation++;
      _reloadFromDb();
      notifyListeners();
    }
  }

  String _audioSigForPath(String path) {
    final rows = _db.select(
      'SELECT audio_sig FROM local_track WHERE path = ?',
      [path],
    );
    if (rows.isNotEmpty) return rows.first['audio_sig'] as String;
    final removedRows = _db.select(
      'SELECT audio_sig FROM local_removed_track WHERE path = ?',
      [path],
    );
    if (removedRows.isNotEmpty) {
      return (removedRows.first['audio_sig'] as String?) ?? '';
    }
    return '';
  }

  String? _extractOpAudioSig(SyncOp op) {
    final audioSig = op.payload['audioSig'];
    if (audioSig is String && audioSig.isNotEmpty) return audioSig;
    if (op.entityId.startsWith('sig:') && op.entityId.length > 4) {
      return op.entityId.substring(4);
    }
    return null;
  }

  Set<String> _resolveSyncTrackTargets(SyncOp op) {
    final targets = <String>{};
    final sig = _extractOpAudioSig(op);
    if (sig != null) {
      final matches = _db.select(
        'SELECT path FROM local_track WHERE audio_sig = ?',
        [sig],
      );
      for (final row in matches) {
        targets.add(row['path'] as String);
      }
      // Never fall back to sender's path when content signature is known.
      return targets;
    }
    final rawPath = op.payload['path'];
    if (rawPath is String && rawPath.isNotEmpty) {
      targets.add(rawPath);
    } else if (!op.entityId.startsWith('sig:')) {
      targets.add(op.entityId);
    }
    return targets;
  }

  Set<String> _resolveSyncRemovedTargets(SyncOp op) {
    final targets = <String>{};
    final sig = _extractOpAudioSig(op);
    if (sig != null) {
      for (final row in _db.select(
        'SELECT path FROM local_removed_track WHERE audio_sig = ?',
        [sig],
      )) {
        targets.add(row['path'] as String);
      }
      for (final row in _db.select(
        'SELECT path FROM local_track WHERE audio_sig = ?',
        [sig],
      )) {
        targets.add(row['path'] as String);
      }
      return targets;
    }
    final rawPath = op.payload['path'];
    if (rawPath is String && rawPath.isNotEmpty) {
      targets.add(rawPath);
    } else if (!op.entityId.startsWith('sig:')) {
      targets.add(op.entityId);
    }
    return targets;
  }

  String? _preferredLocalTrackPathForAudioSig(String audioSig) {
    if (audioSig.isEmpty) return null;
    final rows = _db.select(
      '''
      SELECT t.path, d.decision
      FROM local_track t
      LEFT JOIN local_duplicate_decision d ON d.path = t.path
      WHERE t.audio_sig = ?
      ORDER BY CASE WHEN d.decision = 'hidden' THEN 1 ELSE 0 END, t.path ASC
      ''',
      [audioSig],
    );
    if (rows.isEmpty) return null;
    for (final row in rows) {
      final path = row['path'] as String;
      if ((row['decision'] as String?) != 'hidden' &&
          !_autoHiddenPaths.contains(path)) {
        return path;
      }
    }
    return rows.first['path'] as String;
  }

  Set<String> _allLocalPathsForAudioSig(String audioSig) {
    if (audioSig.isEmpty) return const {};
    return {
      for (final row in _db.select(
        'SELECT path FROM local_track WHERE audio_sig = ?',
        [audioSig],
      ))
        row['path'] as String,
      for (final row in _db.select(
        'SELECT path FROM local_removed_track WHERE audio_sig = ?',
        [audioSig],
      ))
        row['path'] as String,
    };
  }

  /// Applies any winning LWW sync state to newly indexed or transferred tracks.
  /// Returns the subset of [paths] that were immediately moved back to
  /// `local_removed_track` because an active `trackDelete` tombstone won.
  Set<String> _reconcileSyncLwwForPaths(
    Iterable<String> paths,
    Set<String> oldArt,
  ) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final tombstoned = <String>{};
    final playlistEntries = syncEngine.allState(SyncOpKind.playlistTrack);
    final bySig = <String, List<SyncLwwEntry>>{};
    for (final entry in playlistEntries) {
      final sig = entry.payload['audioSig'];
      if (sig is String && sig.isNotEmpty) {
        (bySig[sig] ??= <SyncLwwEntry>[]).add(entry);
      }
    }
    for (final path in paths) {
      final rows = _db.select(
        'SELECT audio_sig FROM local_track WHERE path = ?',
        [path],
      );
      if (rows.isEmpty) continue;
      final audioSig = rows.first['audio_sig'] as String;
      if (audioSig.isEmpty) continue;
      final entityId = 'sig:$audioSig';
      final deleteState = syncEngine.stateFor(SyncOpKind.trackDelete, entityId);
      if (deleteState != null && deleteState.payload['deleted'] == true) {
        final remote = deleteState.originDeviceId != syncEngine.localDeviceId
            ? 1
            : 0;
        _db.execute(
          '''
          INSERT INTO local_removed_track (path, size, mtime_ms, audio_sig, title, artist, origin_remote)
          SELECT path, size, mtime_ms, audio_sig, title, artist, ? FROM local_track WHERE path = ?
          ON CONFLICT(path) DO UPDATE SET
            size = excluded.size,
            mtime_ms = excluded.mtime_ms,
            audio_sig = excluded.audio_sig,
            title = excluded.title,
            artist = excluded.artist,
            origin_remote = excluded.origin_remote
          ''',
          [remote, path],
        );
        _db.execute('DELETE FROM local_track WHERE path = ?', [path]);
        tombstoned.add(path);
        continue;
      }

      final meta = syncEngine.stateFor(SyncOpKind.trackMeta, entityId);
      if (meta != null) {
        final title = meta.payload['title'];
        final artist = meta.payload['artist'];
        if (title is String && artist is String) {
          _db.execute(
            '''
            INSERT INTO local_track_override (path, title, artist, artwork_path, updated_at)
            VALUES (?, ?, ?, COALESCE((SELECT artwork_path FROM local_track_override WHERE path = ?), ''), ?)
            ON CONFLICT(path) DO UPDATE SET
              title = excluded.title,
              artist = excluded.artist,
              updated_at = excluded.updated_at
            ''',
            [path, title, artist, path, now],
          );
        }
      }
      final art = _trackOverrides[path]?.artworkPath;
      if (art != null && art.isNotEmpty && _coverHash(audioSig) == '') {
        oldArt.add(art);
        _db.execute(
          "UPDATE local_track_override SET artwork_path = '' WHERE path = ?",
          [path],
        );
      }

      final fav = syncEngine.stateFor(SyncOpKind.favorite, entityId);
      if (fav != null) {
        if (fav.payload['value'] == true) {
          _db.execute(
            'INSERT OR IGNORE INTO local_favorite (path) VALUES (?)',
            [path],
          );
        } else {
          _db.execute('DELETE FROM local_favorite WHERE path = ?', [path]);
        }
      }

      final memberships = bySig[audioSig];
      if (memberships != null) {
        for (final entry in memberships) {
          final playlistId = entry.payload['playlistId'];
          if (playlistId is! String || playlistId.isEmpty) continue;
          if (entry.payload['present'] == true) {
            final position = entry.payload['position'];
            _db.execute(
              '''
              INSERT INTO user_playlist_track (playlist_id, track_key, position, added_at)
              SELECT ?, ?, ?, ?
              WHERE EXISTS (SELECT 1 FROM user_playlist WHERE id = ?)
              ON CONFLICT(playlist_id, track_key) DO UPDATE SET
                position = excluded.position
              ''',
              [
                playlistId,
                path,
                position is int ? position : 0,
                now,
                playlistId,
              ],
            );
          } else {
            _db.execute(
              'DELETE FROM user_playlist_track WHERE playlist_id = ? AND track_key = ?',
              [playlistId, path],
            );
          }
        }
      }
    }
    return tombstoned;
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
    final rateRows = _db.select(
      "SELECT value FROM local_meta WHERE key = 'playback_rate'",
    );
    if (rateRows.isNotEmpty) {
      final rate = double.tryParse(rateRows.first['value'] as String);
      if (rate != null) _playbackRate = normalizePlaybackRate(rate);
    }
    final modes = _db.select(
      "SELECT key, value FROM local_meta WHERE key IN "
      "('shuffle', 'repeat', 'lan_sync_enabled', 'title_bar_hidden', 'ducking_volume_percent')",
    );
    for (final row in modes) {
      final value = row['value'];
      switch (row['key']) {
        case 'ducking_volume_percent':
          _duckingVolumePercent = int.tryParse(value as String)?.clamp(0, 100);
        case 'shuffle':
          _shuffle = value == '1';
        case 'repeat':
          _repeat = RepeatMode.values.firstWhere(
            (mode) => mode.name == value,
            orElse: () => RepeatMode.off,
          );
        case 'lan_sync_enabled':
          _lanSyncEnabled = value == '1';
        case 'title_bar_hidden':
          _titleBarHidden = value == '1';
      }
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
    final deviceIdRows = _db.select(
      "SELECT value FROM local_meta WHERE key = 'sync_device_id'",
    );
    if (deviceIdRows.isNotEmpty &&
        (deviceIdRows.first['value'] as String).isNotEmpty) {
      _syncDeviceId = deviceIdRows.first['value'] as String;
    } else {
      _syncDeviceId = generateSyncDeviceId();
      _db.execute(
        "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('sync_device_id', ?)",
        [_syncDeviceId],
      );
    }
    final displayNameRows = _db.select(
      "SELECT value FROM local_meta WHERE key = 'sync_display_name'",
    );
    if (displayNameRows.isNotEmpty &&
        (displayNameRows.first['value'] as String).trim().isNotEmpty) {
      _syncDisplayName = (displayNameRows.first['value'] as String).trim();
    } else {
      _syncDisplayName = defaultSyncDisplayName();
    }
    _reloadSyncPeers();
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

  void setTitleBarHidden(bool hidden) {
    if (_disposed || _titleBarHidden == hidden) return;
    _db.execute(
      "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('title_bar_hidden', ?)",
      [hidden ? '1' : '0'],
    );
    _titleBarHidden = hidden;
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

  Future<void> setPlaybackRate(double rate) async {
    if (_disposed) return;
    final normalized = normalizePlaybackRate(rate);
    if (_playbackRate == normalized) return;
    _playbackRate = normalized;
    _db.execute(
      "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('playback_rate', ?)",
      [normalized.toStringAsFixed(2)],
    );
    notifyListeners();
  }

  void setDuckingVolumePercent(int percent) {
    final normalized = percent.clamp(0, 100);
    if (_disposed || _duckingVolumePercent == normalized) return;
    _db.execute(
      "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('ducking_volume_percent', ?)",
      [normalized.toString()],
    );
    _duckingVolumePercent = normalized;
  }

  // Playback publishes mode changes itself. Do not trigger a catalog refresh
  // or LAN replication for device-local transport settings.
  void setPlaybackModes({required bool shuffle, required RepeatMode repeat}) {
    if (_disposed || (_shuffle == shuffle && _repeat == repeat)) return;
    _db.execute(
      "INSERT OR REPLACE INTO local_meta (key, value) VALUES "
      "('shuffle', ?), ('repeat', ?)",
      [shuffle ? '1' : '0', repeat.name],
    );
    _shuffle = shuffle;
    _repeat = repeat;
  }

  void setLanSyncEnabled(bool enabled) {
    if (_disposed || _lanSyncEnabled == enabled) return;
    _db.execute(
      "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('lan_sync_enabled', ?)",
      [enabled ? '1' : '0'],
    );
    _lanSyncEnabled = enabled;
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

  void _reloadSyncPeers() {
    final rows = _db.select(
      'SELECT device_id, display_name, platform, last_host, last_port, '
      'peer_key_b64, sync_enabled, paired_at, last_seen_at '
      'FROM sync_peer ORDER BY display_name COLLATE NOCASE, device_id',
    );
    _syncPeers = UnmodifiableListView([
      for (final row in rows)
        SyncPeer(
          deviceId: row['device_id'] as String,
          displayName: row['display_name'] as String,
          platform: row['platform'] as String,
          lastHost: row['last_host'] as String,
          lastPort: row['last_port'] as int,
          peerKeyBase64: row['peer_key_b64'] as String,
          syncEnabled: (row['sync_enabled'] as int) != 0,
          pairedAt: row['paired_at'] as int,
          lastSeenAt: row['last_seen_at'] as int,
        ),
    ]);
  }

  SyncPeer? syncPeerById(String deviceId) {
    for (final peer in _syncPeers) {
      if (peer.deviceId == deviceId) return peer;
    }
    return null;
  }

  Future<void> setSyncDisplayName(String name) async {
    final trimmed = name.trim();
    if (_disposed || trimmed.isEmpty || _syncDisplayName == trimmed) return;
    _syncDisplayName = trimmed;
    _db.execute(
      "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('sync_display_name', ?)",
      [trimmed],
    );
    notifyListeners();
  }

  void upsertSyncPeer(SyncPeer peer) {
    if (_disposed) return;
    _db.execute(
      '''
      INSERT INTO sync_peer (
        device_id, display_name, platform, last_host, last_port,
        peer_key_b64, sync_enabled, paired_at, last_seen_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(device_id) DO UPDATE SET
        display_name = excluded.display_name,
        platform = excluded.platform,
        last_host = excluded.last_host,
        last_port = excluded.last_port,
        peer_key_b64 = excluded.peer_key_b64,
        sync_enabled = excluded.sync_enabled,
        paired_at = excluded.paired_at,
        last_seen_at = excluded.last_seen_at
      ''',
      [
        peer.deviceId,
        peer.displayName,
        peer.platform,
        peer.lastHost,
        peer.lastPort,
        peer.peerKeyBase64,
        peer.syncEnabled ? 1 : 0,
        peer.pairedAt,
        peer.lastSeenAt,
      ],
    );
    _reloadSyncPeers();
    if (peer.syncEnabled) {
      _queueLegacyCoverEdits();
      _queueLegacyTextEdits();
    }
    notifyListeners();
  }

  void updateSyncPeerEndpoint({
    required String deviceId,
    required String displayName,
    required String platform,
    required String host,
    required int port,
    required int lastSeenAt,
  }) {
    if (_disposed) return;
    final existing = syncPeerById(deviceId);
    if (existing == null) return;
    final changed =
        existing.displayName != displayName ||
        existing.platform != platform ||
        existing.lastHost != host ||
        existing.lastPort != port;
    _db.execute(
      '''
      UPDATE sync_peer
      SET display_name = ?, platform = ?, last_host = ?, last_port = ?, last_seen_at = ?
      WHERE device_id = ?
      ''',
      [displayName, platform, host, port, lastSeenAt, deviceId],
    );
    _reloadSyncPeers();
    if (changed) notifyListeners();
  }

  void setSyncPeerEnabled({required String deviceId, required bool enabled}) {
    if (_disposed) return;
    final existing = syncPeerById(deviceId);
    if (existing == null || existing.syncEnabled == enabled) return;
    _db.execute('UPDATE sync_peer SET sync_enabled = ? WHERE device_id = ?', [
      enabled ? 1 : 0,
      deviceId,
    ]);
    _reloadSyncPeers();
    if (enabled) {
      _queueLegacyCoverEdits();
      _queueLegacyTextEdits();
    }
    notifyListeners();
  }

  void removeSyncPeer(String deviceId) {
    if (_disposed) return;
    _db.execute('DELETE FROM sync_peer WHERE device_id = ?', [deviceId]);
    _db.execute('DELETE FROM sync_pending_media WHERE peer_device_id = ?', [
      deviceId,
    ]);
    _reloadSyncPeers();
    notifyListeners();
  }

  /// Queues [paths] for targeted media push to every enabled paired peer.
  ///
  /// Pending paths survive restarts and are cleared per peer only after that
  /// peer acknowledges a targeted or full media exchange.
  void _enqueuePendingSyncMedia(Iterable<String> paths) {
    if (_disposed) return;
    final unique = {
      for (final path in paths)
        if (path.isNotEmpty) path,
    };
    if (unique.isEmpty) return;
    final peerIds = [
      for (final peer in _syncPeers)
        if (peer.syncEnabled) peer.deviceId,
    ];
    if (peerIds.isEmpty) return;
    syncEngine.store.runInTransaction(() {
      final insert = _db.prepare(
        'INSERT OR REPLACE INTO sync_pending_media (peer_device_id, path) '
        'VALUES (?, ?)',
      );
      try {
        for (final peerId in peerIds) {
          for (final path in unique) {
            insert.execute([peerId, path]);
          }
        }
      } finally {
        insert.dispose();
      }
    });
  }

  /// Snapshot the queue row IDs. Re-enqueueing a path replaces the row, so
  /// an older, still in-flight acknowledgement cannot erase a newer edit.
  Map<String, int> pendingSyncMediaForPeer(String deviceId) {
    if (_disposed || deviceId.isEmpty) return const {};
    return {
      for (final row in _db.select(
        'SELECT path, rowid FROM sync_pending_media WHERE peer_device_id = ? '
        'ORDER BY path',
        [deviceId],
      ))
        row['path'] as String: row['rowid'] as int,
    };
  }

  /// Clears acknowledged pending paths for [deviceId].
  void clearPendingSyncMediaForPeer(String deviceId, Map<String, int> pending) {
    if (_disposed || deviceId.isEmpty || pending.isEmpty) return;
    _db.execute('BEGIN');
    try {
      final delete = _db.prepare(
        'DELETE FROM sync_pending_media '
        'WHERE peer_device_id = ? AND path = ? AND rowid = ?',
      );
      try {
        for (final entry in pending.entries) {
          delete.execute([deviceId, entry.key, entry.value]);
        }
      } finally {
        delete.dispose();
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void _removePendingSyncMedia(Iterable<String> paths) {
    if (_disposed) return;
    final unique = {
      for (final path in paths)
        if (path.isNotEmpty) path,
    };
    if (unique.isEmpty) return;
    final delete = _db.prepare('DELETE FROM sync_pending_media WHERE path = ?');
    try {
      for (final path in unique) {
        delete.execute([path]);
      }
    } finally {
      delete.dispose();
    }
  }

  /// Applies winning remote sync operations to the local catalog tables inside
  /// the caller's op-log transaction so op-log, vectors, LWW, and catalog commit
  /// or roll back atomically.
  ///
  /// Remote application never calls [syncEngine.recordLocal], so no echo loop
  /// can ever be created.
  void _applyRemoteSyncOpsToDb(List<SyncOp> ops) {
    if (_disposed || ops.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final op in ops) {
      switch (op.kind) {
        case SyncOpKind.favorite:
          final value = op.payload['value'] == true;
          for (final target in _resolveSyncTrackTargets(op)) {
            if (value) {
              _db.execute(
                'INSERT OR IGNORE INTO local_favorite (path) '
                'SELECT path FROM local_track WHERE path = ?',
                [target],
              );
            } else {
              _db.execute('DELETE FROM local_favorite WHERE path = ?', [
                target,
              ]);
            }
          }
        case SyncOpKind.trackMeta:
          if (op.entityId.startsWith('art:sig:')) {
            final sig = op.entityId.substring('art:sig:'.length);
            if (sig.isNotEmpty && _coverHash(sig) == '') {
              _db.execute(
                "UPDATE local_track_override SET artwork_path = '', updated_at = ? "
                "WHERE path IN (SELECT path FROM local_track WHERE audio_sig = ?)",
                [now, sig],
              );
            }
            continue;
          }
          if (op.entityId.startsWith('lrc:sig:')) {
            continue;
          }
          final title = op.payload['title'];
          final artist = op.payload['artist'];
          if (title is String && artist is String) {
            for (final target in _resolveSyncTrackTargets(op)) {
              _db.execute(
                '''
                INSERT INTO local_track_override (path, title, artist, artwork_path, updated_at)
                VALUES (?, ?, ?, COALESCE((SELECT artwork_path FROM local_track_override WHERE path = ?), ''), ?)
                ON CONFLICT(path) DO UPDATE SET
                  title = excluded.title,
                  artist = excluded.artist,
                  updated_at = excluded.updated_at
                ''',
                [target, title, artist, target, now],
              );
            }
          }
        case SyncOpKind.trackDelete:
          final deleted = op.payload['deleted'] == true;
          if (deleted) {
            for (final path in _resolveSyncTrackTargets(op)) {
              _db.execute(
                '''
                INSERT INTO local_removed_track (path, size, mtime_ms, audio_sig, title, artist, origin_remote)
                SELECT path, size, mtime_ms, audio_sig, title, artist, 1 FROM local_track WHERE path = ?
                ON CONFLICT(path) DO UPDATE SET
                  size = excluded.size,
                  mtime_ms = excluded.mtime_ms,
                  audio_sig = excluded.audio_sig,
                  title = excluded.title,
                  artist = excluded.artist
                ''',
                [path],
              );
              _db.execute('DELETE FROM local_track WHERE path = ?', [path]);
            }
          } else {
            for (final path in _resolveSyncRemovedTargets(op)) {
              _clearRemoval(path);
            }
          }
        case SyncOpKind.playlist:
          final deleted = op.payload['deleted'] == true;
          if (deleted) {
            _db.execute('DELETE FROM user_playlist WHERE id = ?', [
              op.entityId,
            ]);
          } else {
            final name = op.payload['name'];
            if (name is String && name.trim().isNotEmpty) {
              _db.execute(
                '''
                INSERT INTO user_playlist (id, name, created_at, updated_at)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                  name = excluded.name,
                  updated_at = excluded.updated_at
                ''',
                [op.entityId, name.trim(), now, now],
              );
              for (final entry in syncEngine.allState(
                SyncOpKind.playlistTrack,
              )) {
                if (entry.payload['playlistId'] != op.entityId) continue;
                _applyRemotePlaylistTrackEntry(
                  playlistId: op.entityId,
                  trackKey: entry.payload['trackKey'],
                  audioSig: entry.payload['audioSig'],
                  present: entry.payload['present'] == true,
                  position: entry.payload['position'],
                  entityId: entry.entityId,
                  now: now,
                );
              }
            }
          }
        case SyncOpKind.playlistTrack:
          final playlistId = op.payload['playlistId'];
          final trackKey = op.payload['trackKey'];
          final audioSig = op.payload['audioSig'];
          final present = op.payload['present'] == true;
          final position = op.payload['position'];
          if (playlistId is String && trackKey is String) {
            _applyRemotePlaylistTrackEntry(
              playlistId: playlistId,
              trackKey: trackKey,
              audioSig: audioSig,
              present: present,
              position: position,
              entityId: op.entityId,
              now: now,
            );
          }
      }
    }
  }

  void _onRemoteSyncOpsCommitted(List<SyncOp> ops) {
    if (_disposed || ops.isEmpty) return;
    final previousRemoved = Set<String>.of(_removedPaths);
    final removedCovers = <String>{};
    final syncedLrcSigs = <String>{};
    for (final op in ops) {
      if (op.kind != SyncOpKind.trackMeta) continue;
      if (op.entityId.startsWith('lrc:sig:')) {
        final sig = op.entityId.substring('lrc:sig:'.length);
        if (sig.isNotEmpty) syncedLrcSigs.add(sig);
        continue;
      }
      if (op.payload['artworkHash'] != '') {
        continue;
      }
      for (final path in _resolveSyncTrackTargets(op)) {
        final art = _trackOverrides[path]?.artworkPath;
        if (art != null && art.isNotEmpty) removedCovers.add(art);
      }
    }
    _reloadPreferences();
    if (removedCovers.isNotEmpty) {
      _artworkRevision++;
      _deleteUnusedCovers(removedCovers);
    }
    if (syncedLrcSigs.isNotEmpty) {
      for (final sig in syncedLrcSigs) {
        final state = _lrcState(sig);
        if (state == null) continue;
        for (final path in _allLocalPathsForAudioSig(sig)) {
          if (state.lrc.isEmpty) {
            deleteSidecarLrcSync(path);
          } else {
            writeSidecarLrcSync(path, state.lrc);
          }
        }
      }
      _lyricsRevision++;
    }
    final restoredAny = previousRemoved.any(
      (path) => !_removedPaths.contains(path),
    );
    if (restoredAny) {
      _generation++;
    }
    _reloadFromDb();
    notifyListeners();
    if (restoredAny) {
      unawaited(rescan(restoreRemoved: false));
    }
  }

  void _applyRemotePlaylistTrackEntry({
    required String playlistId,
    required Object? trackKey,
    required Object? audioSig,
    required bool present,
    required Object? position,
    required String entityId,
    required int now,
  }) {
    final sig = audioSig is String && audioSig.isNotEmpty
        ? audioSig
        : _extractPlaylistTrackSig(entityId);
    if (sig != null && sig.isNotEmpty) {
      if (present) {
        final resolvedPath = _preferredLocalTrackPathForAudioSig(sig);
        if (resolvedPath == null) return;
        _db.execute(
          '''
          INSERT INTO user_playlist_track (playlist_id, track_key, position, added_at)
          SELECT ?, ?, ?, ?
          WHERE EXISTS (SELECT 1 FROM user_playlist WHERE id = ?)
          ON CONFLICT(playlist_id, track_key) DO UPDATE SET
            position = excluded.position
          ''',
          [
            playlistId,
            resolvedPath,
            position is int ? position : 0,
            now,
            playlistId,
          ],
        );
      } else {
        for (final path in _allLocalPathsForAudioSig(sig)) {
          _db.execute(
            'DELETE FROM user_playlist_track WHERE playlist_id = ? AND track_key = ?',
            [playlistId, path],
          );
        }
      }
      return;
    }
    if (trackKey is! String || trackKey.isEmpty) return;
    if (present) {
      _db.execute(
        '''
        INSERT INTO user_playlist_track (playlist_id, track_key, position, added_at)
        SELECT ?, ?, ?, ?
        WHERE EXISTS (SELECT 1 FROM user_playlist WHERE id = ?)
        ON CONFLICT(playlist_id, track_key) DO UPDATE SET
          position = excluded.position
        ''',
        [playlistId, trackKey, position is int ? position : 0, now, playlistId],
      );
    } else {
      _db.execute(
        'DELETE FROM user_playlist_track WHERE playlist_id = ? AND track_key = ?',
        [playlistId, trackKey],
      );
    }
  }

  static String? _extractPlaylistTrackSig(String entityId) {
    const marker = '\u0000sig:';
    final idx = entityId.indexOf(marker);
    if (idx < 0 || idx + marker.length >= entityId.length) return null;
    return entityId.substring(idx + marker.length);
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
  }) async {
    if (localPath != null && localPath.isNotEmpty) {
      final diskSidecar = await readSidecarLyrics(localPath);
      if (_disposed || (isCancelled?.call() ?? false)) {
        return const LyricsLookupResult.notFound();
      }
      if (diskSidecar != null) {
        return LyricsLookupResult.found(diskSidecar);
      }
      final syncedLrc = readSyncedLrc(localPath);
      if (syncedLrc != null) {
        final parsed = parseLrc(syncedLrc, source: LyricsSource.sidecar);
        if (parsed != null) {
          return LyricsLookupResult.found(parsed);
        }
      }
    }
    return _remoteLyrics.resolve(
      title: title,
      artist: artist,
      album: album,
      duration: duration,
      localPath: null,
      allowNetwork: _remoteLyricsEnabled,
      forceRefresh: forceRefresh,
      isCancelled: isCancelled,
    );
  }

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
        path TEXT PRIMARY KEY,
        origin_remote INTEGER NOT NULL DEFAULT 0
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
      CREATE TABLE IF NOT EXISTS sync_peer (
        device_id TEXT PRIMARY KEY,
        display_name TEXT NOT NULL,
        platform TEXT NOT NULL,
        last_host TEXT NOT NULL DEFAULT '',
        last_port INTEGER NOT NULL DEFAULT 0,
        peer_key_b64 TEXT NOT NULL,
        sync_enabled INTEGER NOT NULL DEFAULT 1,
        paired_at INTEGER NOT NULL,
        last_seen_at INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE IF NOT EXISTS sync_op_log (
        origin_device_id TEXT NOT NULL,
        seq INTEGER NOT NULL,
        lamport_ts INTEGER NOT NULL,
        kind TEXT NOT NULL,
        entity_id TEXT NOT NULL,
        payload_json TEXT NOT NULL,
        PRIMARY KEY (origin_device_id, seq)
      );
      CREATE TABLE IF NOT EXISTS sync_lww_state (
        kind TEXT NOT NULL,
        entity_id TEXT NOT NULL,
        lamport_ts INTEGER NOT NULL,
        origin_device_id TEXT NOT NULL,
        payload_json TEXT NOT NULL,
        PRIMARY KEY (kind, entity_id)
      );
      CREATE TABLE IF NOT EXISTS sync_vector (
        device_id TEXT PRIMARY KEY,
        max_seq INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS sync_pending_media (
        peer_device_id TEXT NOT NULL,
        path TEXT NOT NULL,
        PRIMARY KEY (peer_device_id, path)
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
    final removedCols = _db.select('PRAGMA table_info(local_removed_track)');
    if (!removedCols.any((row) => row['name'] == 'size')) {
      _db.execute('ALTER TABLE local_removed_track ADD COLUMN size INTEGER');
    }
    if (!removedCols.any((row) => row['name'] == 'mtime_ms')) {
      _db.execute(
        'ALTER TABLE local_removed_track ADD COLUMN mtime_ms INTEGER',
      );
    }
    if (!removedCols.any((row) => row['name'] == 'audio_sig')) {
      _db.execute(
        "ALTER TABLE local_removed_track ADD COLUMN audio_sig TEXT NOT NULL DEFAULT ''",
      );
    }
    if (!removedCols.any((row) => row['name'] == 'title')) {
      _db.execute(
        "ALTER TABLE local_removed_track ADD COLUMN title TEXT NOT NULL DEFAULT ''",
      );
    }
    if (!removedCols.any((row) => row['name'] == 'artist')) {
      _db.execute(
        "ALTER TABLE local_removed_track ADD COLUMN artist TEXT NOT NULL DEFAULT ''",
      );
    }
    if (!removedCols.any((row) => row['name'] == 'origin_remote')) {
      _db.execute(
        'ALTER TABLE local_removed_track ADD COLUMN origin_remote INTEGER NOT NULL DEFAULT 0',
      );
      final deviceRows = _db.select(
        "SELECT value FROM local_meta WHERE key = 'sync_device_id'",
      );
      final localDeviceId = deviceRows.isEmpty
          ? ''
          : deviceRows.first['value'] as String;
      if (localDeviceId.isNotEmpty) {
        _db.execute(
          '''
          UPDATE local_removed_track SET origin_remote = 1
          WHERE EXISTS (
            SELECT 1 FROM sync_lww_state s
            WHERE s.kind = 'track_delete'
              AND s.origin_device_id != ?
              AND s.entity_id = CASE
                WHEN local_removed_track.audio_sig != ''
                  THEN 'sig:' || local_removed_track.audio_sig
                ELSE local_removed_track.path
              END
              AND s.payload_json LIKE '%"deleted":true%'
          )
          ''',
          [localDeviceId],
        );
      }
    }
    final dupCols = _db.select('PRAGMA table_info(local_duplicate_decision)');
    if (!dupCols.any((row) => row['name'] == 'size')) {
      _db.execute(
        'ALTER TABLE local_duplicate_decision ADD COLUMN size INTEGER',
      );
    }
    if (!dupCols.any((row) => row['name'] == 'mtime_ms')) {
      _db.execute(
        'ALTER TABLE local_duplicate_decision ADD COLUMN mtime_ms INTEGER',
      );
    }
    if (!dupCols.any((row) => row['name'] == 'audio_sig')) {
      _db.execute(
        "ALTER TABLE local_duplicate_decision ADD COLUMN audio_sig TEXT NOT NULL DEFAULT ''",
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
    _audioSigByPath
      ..clear()
      ..addEntries([
        for (final row in trackRows)
          MapEntry(row['path'] as String, row['audio_sig'] as String),
      ]);
    _trackSizeByPath
      ..clear()
      ..addEntries([
        for (final row in trackRows)
          MapEntry(row['path'] as String, row['size'] as int),
      ]);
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
    _autoHiddenPaths = UnmodifiableSetView(analysis.autoHiddenPaths);
    _pendingDuplicateGroups = analysis.pendingGroups;
    final visible = <Track>[];
    final missing = <String>{};
    Set<String>? legacyPaths;
    for (final item in candidates) {
      if (decisions[item.path] == DuplicateDecision.hidden ||
          analysis.autoHiddenPaths.contains(item.path)) {
        continue;
      }
      final track = item.track;
      visible.add(track);
      if (item.audioSig.isNotEmpty &&
          !_trackOverrides.containsKey(item.path) &&
          (_needsTransferMetadata(item.path, track.title, track.artist) ||
              track.artist.trim().isEmpty)) {
        legacyPaths ??= _db
            .select('SELECT path FROM local_transfer_media')
            .map((row) => row['path'] as String)
            .toSet();
        if (legacyPaths.contains(item.path)) missing.add(item.audioSig);
      }
    }
    _tracks = UnmodifiableListView(visible);
    _missingTransferMetadata = UnmodifiableSetView(missing);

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
    final devicePrefix = _syncDeviceId.length >= 8
        ? _syncDeviceId.substring(0, 8)
        : _syncDeviceId;
    final id = 'pl_${now}_${devicePrefix}_${_playlistSeq++}';
    syncEngine.store.runInTransaction(() {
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
      syncEngine.recordLocal(
        kind: SyncOpKind.playlist,
        entityId: id,
        payload: {'name': name, 'deleted': false},
      );
      if (initialTrackKey != null && initialTrackKey.isNotEmpty) {
        final audioSig = _audioSigForPath(initialTrackKey);
        final memberKey = audioSig.isNotEmpty
            ? 'sig:$audioSig'
            : initialTrackKey;
        syncEngine.recordLocal(
          kind: SyncOpKind.playlistTrack,
          entityId: playlistTrackEntityId(id, memberKey),
          payload: {
            'playlistId': id,
            'trackKey': initialTrackKey,
            'audioSig': audioSig,
            'present': true,
            'position': 0,
          },
        );
      }
    });
    _reloadFromDb();
    notifyListeners();
    return _userPlaylists.where((p) => p.id == id).firstOrNull;
  }

  void renamePlaylist(String playlistId, String rawName) {
    if (_disposed) return;
    final name = rawName.trim();
    if (name.isEmpty) return;
    syncEngine.store.runInTransaction(() {
      _db.execute(
        'UPDATE user_playlist SET name = ?, updated_at = ? WHERE id = ?',
        [name, DateTime.now().millisecondsSinceEpoch, playlistId],
      );
      if (_db.updatedRows > 0) {
        syncEngine.recordLocal(
          kind: SyncOpKind.playlist,
          entityId: playlistId,
          payload: {'name': name, 'deleted': false},
        );
      }
    });
    _reloadFromDb();
    notifyListeners();
  }

  void deletePlaylist(String playlistId) {
    if (_disposed) return;
    syncEngine.store.runInTransaction(() {
      _db.execute('DELETE FROM user_playlist WHERE id = ?', [playlistId]);
      if (_db.updatedRows > 0) {
        syncEngine.recordLocal(
          kind: SyncOpKind.playlist,
          entityId: playlistId,
          payload: {'name': '', 'deleted': true},
        );
      }
    });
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
    syncEngine.store.runInTransaction(() {
      final maxPosRow = _db.select(
        'SELECT COALESCE(MAX(position), -1) AS max_pos FROM user_playlist_track WHERE playlist_id = ?',
        [playlistId],
      );
      var nextPos = (maxPosRow.first['max_pos'] as int) + 1;
      final startPos = nextPos;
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
      for (var i = 0; i < keys.length; i++) {
        final key = keys[i];
        final audioSig = _audioSigForPath(key);
        final memberKey = audioSig.isNotEmpty ? 'sig:$audioSig' : key;
        syncEngine.recordLocal(
          kind: SyncOpKind.playlistTrack,
          entityId: playlistTrackEntityId(playlistId, memberKey),
          payload: {
            'playlistId': playlistId,
            'trackKey': key,
            'audioSig': audioSig,
            'present': true,
            'position': startPos + i,
          },
        );
      }
    });
    _reloadFromDb();
    notifyListeners();
  }

  void removeTrackFromPlaylist(String playlistId, String trackKey) {
    if (_disposed) return;
    syncEngine.store.runInTransaction(() {
      _db.execute(
        'DELETE FROM user_playlist_track WHERE playlist_id = ? AND track_key = ?',
        [playlistId, trackKey],
      );
      if (_db.updatedRows > 0) {
        final audioSig = _audioSigForPath(trackKey);
        final memberKey = audioSig.isNotEmpty ? 'sig:$audioSig' : trackKey;
        syncEngine.recordLocal(
          kind: SyncOpKind.playlistTrack,
          entityId: playlistTrackEntityId(playlistId, memberKey),
          payload: {
            'playlistId': playlistId,
            'trackKey': trackKey,
            'audioSig': audioSig,
            'present': false,
            'position': 0,
          },
        );
      }
      _db.execute('UPDATE user_playlist SET updated_at = ? WHERE id = ?', [
        DateTime.now().millisecondsSinceEpoch,
        playlistId,
      ]);
    });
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
        INSERT INTO local_duplicate_decision (path, group_key, decision, updated_at, size, mtime_ms, audio_sig)
        VALUES (
          ?, ?, ?, ?,
          (SELECT size FROM local_track WHERE path = ?),
          (SELECT mtime_ms FROM local_track WHERE path = ?),
          COALESCE((SELECT audio_sig FROM local_track WHERE path = ?), '')
        )
        ON CONFLICT(path) DO UPDATE SET
          group_key = excluded.group_key,
          decision = excluded.decision,
          updated_at = excluded.updated_at,
          size = COALESCE(excluded.size, local_duplicate_decision.size),
          mtime_ms = COALESCE(excluded.mtime_ms, local_duplicate_decision.mtime_ms),
          audio_sig = CASE WHEN excluded.audio_sig != '' THEN excluded.audio_sig ELSE local_duplicate_decision.audio_sig END
      ''');
      try {
        for (final entry in entries.entries) {
          stmt.execute([
            entry.key,
            groupKey,
            entry.value == DuplicateDecision.hidden ? 'hidden' : 'keep',
            now,
            entry.key,
            entry.key,
            entry.key,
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

  /// Registers a single file received into the managed transfer directory
  /// before acknowledging the sender.
  Future<Track?> registerTransferredTrack(String rawFilePath) =>
      importExternalTrack(
        rawFilePath,
        folderPath: _transferredMusicDir.path,
        folderLabel: _transferFolderLabel,
        isTransferredMedia: true,
      );

  /// Registers [folderPath] if needed and immediately indexes [filePath]
  /// without waiting for a full folder rescan.
  Future<Track?> importExternalTrack(
    String rawFilePath, {
    required String folderPath,
    String folderLabel = 'Sone Downloads',
    String? fallbackTitle,
    String? fallbackArtist,
    Duration? fallbackDuration,
    bool isTransferredMedia = false,
  }) async {
    if (_disposed) return null;
    final file = File(rawFilePath).absolute;
    if (!isSupportedAudioPath(file.path)) return null;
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

    var tombstoned = const <String>{};
    final oldArt = <String>{};
    _db.execute('BEGIN');
    try {
      _db.execute(
        '''
        INSERT INTO local_folder (path, label, added_at) VALUES (?, ?, ?)
        ON CONFLICT(path) DO UPDATE SET label = excluded.label
        ''',
        [normalizedFolder, label, DateTime.now().millisecondsSinceEpoch],
      );
      if (isTransferredMedia) {
        _db.execute(
          'INSERT OR IGNORE INTO local_transfer_media (path) VALUES (?)',
          [file.path],
        );
      }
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
      tombstoned = _reconcileSyncLwwForPaths([file.path], oldArt);
      _db.execute('COMMIT');
      if (tombstoned.contains(file.path)) {
        _removedPaths.add(file.path);
      } else {
        _removedPaths.remove(file.path);
      }
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }

    _generation++;
    _refreshClearedCovers(oldArt);
    _reloadFromDb();
    if (!tombstoned.contains(file.path)) {
      _applyWinningSyncedLrcForPaths([file.path]);
      _syncLocalSidecarLrcForPaths([file.path]);
    }
    if (!isTransferredMedia && !tombstoned.contains(file.path)) {
      _enqueuePendingSyncMedia([file.path]);
    }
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
    _removePendingSyncMedia([
      for (final row in removedRows) row['path'] as String,
    ]);
    _generation++;
    _reloadFromDb();
    notifyListeners();
  }

  /// Removes catalog entries only. Files, artwork, overrides, and playlist
  /// references remain intact; an explicit [rescan] can restore the entries.
  void removeTracks(Set<String> paths) {
    _removeCatalogRows(paths, restoreOnRescan: true);
  }

  /// Fast count of distinct hidden duplicates (manual and auto-hidden) plus
  /// removed catalog entries.
  int get hiddenLocalFilesCount {
    if (_disposed) return 0;
    final hiddenPaths = <String>{
      for (final row in _db.select(
        "SELECT d.path FROM local_duplicate_decision d "
        "JOIN local_track t ON t.path = d.path WHERE d.decision = 'hidden'",
      ))
        row['path'] as String,
      ..._autoHiddenPaths,
      for (final row in _db.select('SELECT path FROM local_removed_track'))
        row['path'] as String,
    };
    return hiddenPaths.length;
  }

  /// Lists every hidden duplicate (manual and auto-hidden) and removed track
  /// across watched folders, enriched with actual file size and disk presence.
  List<HiddenLocalFile> listHiddenLocalFiles() {
    if (_disposed) return const [];
    final results = <String, HiddenLocalFile>{};

    final dupRows = _db.select('''
      SELECT t.path, t.folder_path, t.title, t.artist, t.size
      FROM local_duplicate_decision d
      JOIN local_track t ON t.path = d.path
      WHERE d.decision = 'hidden'
      ORDER BY LOWER(t.title) ASC, t.path ASC
    ''');
    for (final row in dupRows) {
      final path = row['path'] as String;
      final file = File(path);
      final exists = file.existsSync();
      final size = exists
          ? _safeFileSize(file, row['size'] as int)
          : (row['size'] as int);
      results[path] = HiddenLocalFile(
        path: path,
        folderPath: row['folder_path'] as String,
        title: row['title'] as String,
        artist: row['artist'] as String,
        sizeBytes: size,
        kind: HiddenLocalFileKind.duplicate,
        existsOnDisk: exists,
      );
    }

    if (_autoHiddenPaths.isNotEmpty) {
      final selectTrack = _db.prepare(
        'SELECT folder_path, title, artist, size FROM local_track WHERE path = ?',
      );
      try {
        for (final path in _autoHiddenPaths) {
          if (results.containsKey(path)) continue;
          final rows = selectTrack.select([path]);
          if (rows.isEmpty) continue;
          final row = rows.first;
          final file = File(path);
          final exists = file.existsSync();
          final size = exists
              ? _safeFileSize(file, row['size'] as int)
              : (row['size'] as int);
          results[path] = HiddenLocalFile(
            path: path,
            folderPath: row['folder_path'] as String,
            title: row['title'] as String,
            artist: row['artist'] as String,
            sizeBytes: size,
            kind: HiddenLocalFileKind.duplicate,
            existsOnDisk: exists,
          );
        }
      } finally {
        selectTrack.dispose();
      }
    }

    final removedRows = _db.select(
      'SELECT path, size, title, artist FROM local_removed_track ORDER BY LOWER(path) ASC',
    );
    for (final row in removedRows) {
      final path = row['path'] as String;
      if (results.containsKey(path)) continue;
      final file = File(path);
      final exists = file.existsSync();
      final savedSize = (row['size'] as int?) ?? 0;
      final size = exists ? _safeFileSize(file, savedSize) : savedSize;
      results[path] = HiddenLocalFile(
        path: path,
        folderPath: _matchingFolderPath(path),
        title: (row['title'] as String?) ?? '',
        artist: (row['artist'] as String?) ?? '',
        sizeBytes: size,
        kind: HiddenLocalFileKind.removed,
        existsOnDisk: exists,
      );
    }

    final list = results.values.toList(growable: false);
    list.sort((a, b) {
      if (a.existsOnDisk != b.existsOnDisk) {
        return a.existsOnDisk ? -1 : 1;
      }
      return b.sizeBytes.compareTo(a.sizeBytes);
    });
    return list;
  }

  String _matchingFolderPath(String filePath) {
    var best = '';
    for (final folder in _folders) {
      if (filePath.startsWith(folder.path) &&
          folder.path.length > best.length) {
        best = folder.path;
      }
    }
    return best;
  }

  static int _safeFileSize(File file, int fallback) {
    try {
      return file.statSync().size;
    } on FileSystemException {
      return fallback;
    }
  }

  // A restore deletes the exclusion before the next scan. Keep the old tags
  // until that scan verifies the audio, rather than deriving them from a nonce.
  void _clearRemoval(String path) {
    if (_folderBasename(path).startsWith('sone-transfer-')) {
      final rows = _db.select(
        'SELECT audio_sig, title, artist FROM local_removed_track WHERE path = ?',
        [path],
      );
      if (rows.isNotEmpty) {
        final row = rows.single;
        _restoredTransferTags[path] = (
          sig: row['audio_sig'] as String,
          title: row['title'] as String,
          artist: row['artist'] as String,
        );
      }
    }
    _db.execute('DELETE FROM local_removed_track WHERE path = ?', [path]);
  }

  /// Restores a hidden duplicate or a removed catalog entry back into the library.
  Future<void> restoreHiddenLocalFile(String path) async {
    if (_disposed || path.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final dupRows = _db.select(
      "SELECT group_key FROM local_duplicate_decision WHERE path = ? AND decision = 'hidden'",
      [path],
    );
    final isAutoHidden = _autoHiddenPaths.contains(path);
    final remRows = _db.select(
      'SELECT path, audio_sig FROM local_removed_track WHERE path = ?',
      [path],
    );
    if (dupRows.isEmpty && !isAutoHidden && remRows.isEmpty) return;

    var audioSig = remRows.isNotEmpty
        ? (remRows.first['audio_sig'] as String? ?? '')
        : '';
    if (remRows.isNotEmpty && audioSig.isEmpty) {
      try {
        final file = File(path);
        if (await file.exists() && await file.length() >= 256) {
          audioSig = await computeAudioContentSignature(path);
        }
      } on FileSystemException {
        // File unavailable; fall back to path identity.
      }
      if (_disposed) return;
    }

    _db.execute('BEGIN');
    try {
      if (dupRows.isNotEmpty) {
        _db.execute(
          "UPDATE local_duplicate_decision SET decision = 'keep', updated_at = ? WHERE path = ?",
          [now, path],
        );
      } else if (isAutoHidden) {
        _db.execute(
          '''
          INSERT INTO local_duplicate_decision (path, group_key, decision, updated_at, size, mtime_ms, audio_sig)
          VALUES (
            ?, 'auto', 'keep', ?,
            (SELECT size FROM local_track WHERE path = ?),
            (SELECT mtime_ms FROM local_track WHERE path = ?),
            COALESCE((SELECT audio_sig FROM local_track WHERE path = ?), '')
          )
          ON CONFLICT(path) DO UPDATE SET
            decision = 'keep',
            updated_at = excluded.updated_at
          ''',
          [path, now, path, path, path],
        );
      }
      if (remRows.isNotEmpty) {
        _clearRemoval(path);
        final entityId = audioSig.isNotEmpty ? 'sig:$audioSig' : path;
        syncEngine.recordLocal(
          kind: SyncOpKind.trackDelete,
          entityId: entityId,
          payload: {'deleted': false, 'path': path, 'audioSig': audioSig},
        );
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }

    if (remRows.isNotEmpty) {
      _removedPaths.remove(path);
      _generation++;
    }
    _reloadFromDb();
    notifyListeners();
    if (remRows.isNotEmpty) {
      await rescan(restoreRemoved: false);
      _enqueuePendingSyncMedia([path]);
      notifyListeners();
    }
  }

  /// Permanently deletes files that are currently hidden duplicates or removed
  /// entries inside a watched local folder, verifying each file still matches
  /// the size and modification time recorded when it was hidden or scanned.
  /// Never deletes arbitrary, unverified, or substituted files.
  Future<({int deleted, int failed})> deleteHiddenLocalFiles(
    Set<String> paths,
  ) async {
    if (_disposed || paths.isEmpty) return (deleted: 0, failed: 0);
    final allowed = <String, ({int? size, int? mtimeMs, String audioSig})>{};
    for (final row in _db.select(
      "SELECT path, size, mtime_ms, COALESCE(audio_sig, '') AS audio_sig FROM local_removed_track",
    )) {
      allowed[row['path'] as String] = (
        size: row['size'] as int?,
        mtimeMs: row['mtime_ms'] as int?,
        audioSig: row['audio_sig'] as String,
      );
    }
    for (final row in _db.select(
      "SELECT d.path, d.size AS d_size, d.mtime_ms AS d_mtime, COALESCE(d.audio_sig, '') AS d_sig, "
      "t.size AS t_size, t.mtime_ms AS t_mtime, COALESCE(t.audio_sig, '') AS t_sig "
      "FROM local_duplicate_decision d "
      "JOIN local_track t ON t.path = d.path WHERE d.decision = 'hidden'",
    )) {
      final path = row['path'] as String;
      final dSig = row['d_sig'] as String;
      final tSig = row['t_sig'] as String;
      allowed[path] = (
        size: (row['d_size'] as int?) ?? (row['t_size'] as int?),
        mtimeMs: (row['d_mtime'] as int?) ?? (row['t_mtime'] as int?),
        audioSig: dSig.isNotEmpty ? dSig : tSig,
      );
    }
    if (_autoHiddenPaths.isNotEmpty) {
      final selectTrack = _db.prepare(
        "SELECT size, mtime_ms, COALESCE(audio_sig, '') AS audio_sig FROM local_track WHERE path = ?",
      );
      try {
        for (final path in _autoHiddenPaths) {
          if (allowed.containsKey(path)) continue;
          final rows = selectTrack.select([path]);
          if (rows.isEmpty) continue;
          allowed[path] = (
            size: rows.first['size'] as int?,
            mtimeMs: rows.first['mtime_ms'] as int?,
            audioSig: rows.first['audio_sig'] as String,
          );
        }
      } finally {
        selectTrack.dispose();
      }
    }
    final folderPrefixes = [for (final folder in _folders) folder.path];

    final verified = <String, ({int? size, int? mtimeMs, String audioSig})>{};
    for (final path in paths) {
      final fingerprint = allowed[path];
      if (fingerprint == null) continue;
      final inWatched = folderPrefixes.any(
        (prefix) =>
            path == prefix ||
            path.startsWith('$prefix/') ||
            path.startsWith('$prefix\\'),
      );
      if (!inWatched && !isTransferredFolder(_matchingFolderPath(path))) {
        continue;
      }
      verified[path] = fingerprint;
    }
    if (verified.isEmpty) return (deleted: 0, failed: paths.length);

    final deleted = <String>{};
    final needsPermission = <String>{};
    final missingOnDisk = <String>{};

    for (final entry in verified.entries) {
      if (_disposed) break;
      final path = entry.key;
      final fingerprint = entry.value;
      try {
        final type = await FileSystemEntity.type(path, followLinks: false);
        if (type == FileSystemEntityType.notFound) {
          missingOnDisk.add(path);
          continue;
        }
        if (type != FileSystemEntityType.file) continue;
        // Never delete a file without a stored fingerprint or whose size, mtime,
        // or content signature changed since it was hidden (protects substituted files).
        if (fingerprint.size == null || fingerprint.mtimeMs == null) {
          continue;
        }
        final file = File(path);
        final stat = await file.stat();
        if (_disposed ||
            stat.size != fingerprint.size ||
            stat.modified.millisecondsSinceEpoch != fingerprint.mtimeMs) {
          continue;
        }
        if (fingerprint.audioSig.isNotEmpty) {
          final actualSig = await computeAudioContentSignature(path);
          if (_disposed || actualSig != fingerprint.audioSig) {
            continue;
          }
        }
        try {
          await file.delete();
          deleted.add(path);
        } on FileSystemException {
          if (_deleteSharedFiles != null) needsPermission.add(path);
        }
      } on FileSystemException {
        continue;
      }
    }

    final deleteSharedFiles = _deleteSharedFiles;
    if (!_disposed && deleteSharedFiles != null && needsPermission.isNotEmpty) {
      final platformDeleted = await deleteSharedFiles(needsPermission);
      deleted.addAll(platformDeleted.where(needsPermission.contains));
    }

    final cleaned = <String>{...deleted, ...missingOnDisk};
    if (cleaned.isNotEmpty) {
      _db.execute('BEGIN');
      try {
        for (final path in cleaned) {
          _db.execute('DELETE FROM local_removed_track WHERE path = ?', [path]);
          _db.execute('DELETE FROM local_duplicate_decision WHERE path = ?', [
            path,
          ]);
          _db.execute('DELETE FROM local_transfer_media WHERE path = ?', [
            path,
          ]);
          _db.execute('DELETE FROM local_track WHERE path = ?', [path]);
        }
        _db.execute('COMMIT');
      } catch (_) {
        _db.execute('ROLLBACK');
        rethrow;
      }
      _removedPaths.removeAll(cleaned);
      _removePendingSyncMedia(cleaned);
      _generation++;
      _reloadFromDb();
      notifyListeners();
      _notifyFilesDeleted(cleaned);
    }
    return (deleted: deleted.length, failed: paths.length - cleaned.length);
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
    _notifyFilesDeleted(deleted);
    return (deleted: deleted.length, failed: paths.length - deleted.length);
  }

  void _removeCatalogRows(Set<String> paths, {required bool restoreOnRescan}) {
    if (_disposed || paths.isEmpty) return;
    final removed = <String>{};
    _db.execute('BEGIN');
    try {
      final readSig = _db.prepare(
        'SELECT audio_sig FROM local_track WHERE path = ?',
      );
      final updateExclusion = restoreOnRescan
          ? _db.prepare('''
              INSERT INTO local_removed_track (path, size, mtime_ms, audio_sig, title, artist, origin_remote)
              SELECT path, size, mtime_ms, audio_sig, title, artist, 0 FROM local_track WHERE path = ?
              ON CONFLICT(path) DO UPDATE SET
                size = excluded.size,
                mtime_ms = excluded.mtime_ms,
                audio_sig = excluded.audio_sig,
                title = excluded.title,
                artist = excluded.artist,
                origin_remote = excluded.origin_remote
            ''')
          : _db.prepare('DELETE FROM local_removed_track WHERE path = ?');
      final removeManaged = restoreOnRescan
          ? null
          : _db.prepare('DELETE FROM local_transfer_media WHERE path = ?');
      final remove = _db.prepare('DELETE FROM local_track WHERE path = ?');
      try {
        for (final path in paths) {
          final sigRows = readSig.select([path]);
          final audioSig = sigRows.isEmpty
              ? ''
              : (sigRows.first['audio_sig'] as String);
          updateExclusion.execute([path]);
          removeManaged?.execute([path]);
          remove.execute([path]);
          if (_db.updatedRows > 0) {
            removed.add(path);
            final entityId = audioSig.isNotEmpty ? 'sig:$audioSig' : path;
            syncEngine.recordLocal(
              kind: SyncOpKind.trackDelete,
              entityId: entityId,
              payload: {'deleted': true, 'path': path, 'audioSig': audioSig},
            );
          }
        }
      } finally {
        readSig.dispose();
        updateExclusion.dispose();
        removeManaged?.dispose();
        remove.dispose();
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    if (removed.isEmpty) return;
    _removePendingSyncMedia(removed);
    if (restoreOnRescan) {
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
      final restoredPaths = <String>{};
      syncEngine.store.runInTransaction(() {
        final remRows = _db.select(
          "SELECT path, COALESCE(audio_sig, '') AS audio_sig, origin_remote FROM local_removed_track",
        );
        for (final row in remRows) {
          // Explicit rescans only restore removals made on this device.
          // Tombstones replicated from another device stay until the user
          // explicitly restores the track in Hidden & removed files.
          if ((row['origin_remote'] as int) != 0) continue;
          final path = row['path'] as String;
          final audioSig = row['audio_sig'] as String;
          _clearRemoval(path);
          final entityId = audioSig.isNotEmpty ? 'sig:$audioSig' : path;
          syncEngine.recordLocal(
            kind: SyncOpKind.trackDelete,
            entityId: entityId,
            payload: {'deleted': false, 'path': path, 'audioSig': audioSig},
          );
          restoredPaths.add(path);
        }
      });
      if (restoredPaths.isNotEmpty) {
        _removedPaths.removeAll(restoredPaths);
        _generation++;
      }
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

  AudioMetadata _preserveTransferTags(
    String path,
    AudioMetadata meta,
    _CachedEntry? existing,
    String? newSig,
  ) {
    if (!_isTransferFilename(path, meta.title)) return meta;
    final restored = _restoredTransferTags[path];
    final title = existing?.title ?? restored?.title ?? '';
    if (!_usableTransferTitle(title) ||
        (newSig != null &&
            (newSig.isEmpty ||
                newSig != (existing?.audioSig ?? restored?.sig)))) {
      return meta;
    }
    return AudioMetadata(
      title: title,
      artist: meta.artist.isNotEmpty
          ? meta.artist
          : existing?.artist ?? restored!.artist,
      album: meta.album.isNotEmpty ? meta.album : existing?.album ?? '',
      duration: meta.duration,
      albumArtist: meta.albumArtist,
      artists: meta.artists,
    );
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
    final isManaged = isTransferredFolder(folder.path);
    final paths = isManaged
        ? _walkTransferredFiles(folder.path)
        : _walkAudioFiles(dir);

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
            toRefreshMetadata.add((
              path: path,
              metadata: isManaged
                  ? _preserveTransferTags(path, meta, existing, null)
                  : meta,
            ));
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
      final parsed = await _readMetadata(path);
      if (_disposed || generation != _generation) return;
      final audioSig = size >= 256
          ? await computeAudioContentSignature(path)
          : '';
      if (_disposed || generation != _generation) return;
      final meta = isManaged
          ? _preserveTransferTags(path, parsed, existing, audioSig)
          : parsed;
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

    final changedMediaPaths = isManaged
        ? const <String>[]
        : [
            for (final item in toUpsert)
              if (!(_audioSigByPath.containsKey(item.path) &&
                  _audioSigByPath[item.path] == item.audioSig &&
                  _trackSizeByPath[item.path] == item.size))
                item.path,
          ];
    var tombstoned = const <String>{};
    final oldArt = <String>{};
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
      if (toUpsert.isNotEmpty || toBackfillSig.isNotEmpty) {
        tombstoned = _reconcileSyncLwwForPaths([
          for (final item in toUpsert) item.path,
          for (final item in toBackfillSig) item.path,
        ], oldArt);
      }
      _db.execute('COMMIT');
      if (tombstoned.isNotEmpty) {
        _removedPaths.addAll(tombstoned);
      }
      for (final item in toUpsert) {
        _restoredTransferTags.remove(item.path);
        _knownEmbeddedArt.remove(item.path);
      }
      for (final path in toDelete) {
        _knownEmbeddedArt.remove(path);
      }
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }

    _refreshClearedCovers(oldArt);
    if (toUpsert.isNotEmpty || toBackfillSig.isNotEmpty) {
      final activeReconciled = [
        for (final item in toUpsert)
          if (!tombstoned.contains(item.path)) item.path,
        for (final item in toBackfillSig)
          if (!tombstoned.contains(item.path)) item.path,
      ];
      _applyWinningSyncedLrcForPaths(activeReconciled);
    }
    if (!isManaged && changedMediaPaths.isNotEmpty) {
      _enqueuePendingSyncMedia([
        for (final path in changedMediaPaths)
          if (!tombstoned.contains(path)) path,
      ]);
    }
    if (toDelete.isNotEmpty) _removePendingSyncMedia(toDelete);
    if (!_disposed && generation == _generation) {
      _reloadFromDb();
      _syncLocalSidecarLrcForPaths([
        for (final track in _tracks) ?track.localPath,
      ]);
      notifyListeners();
    }
  }

  // Only committed managed files are discoverable, including entries removed
  // from the catalog until the next explicit rescan.
  Stream<String> _walkTransferredFiles(String folderPath) async* {
    final prefix = '$folderPath${Platform.pathSeparator}';
    final paths = _db.select('SELECT path FROM local_transfer_media');
    for (final row in paths) {
      if (_disposed) return;
      final path = row['path'] as String;
      if (!path.startsWith(prefix) || !isSupportedAudioPath(path)) {
        continue;
      }
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.file) {
        yield path;
      }
    }
  }

  Stream<String> _walkAudioFiles(Directory root) async* {
    final queue = Queue<Directory>()..add(root);
    while (queue.isNotEmpty) {
      final current = queue.removeFirst();
      try {
        await for (final entity in current.list(followLinks: false)) {
          final name = _folderBasename(entity.path);
          if (name.startsWith('.')) continue;
          if (entity is Directory) {
            if (name == _transferDirectoryName &&
                isTransferredFolder(await entity.resolveSymbolicLinks())) {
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
    _filesDeletedListeners.clear();
    _generation++;
    await _activeScan?.catchError((Object _) {});
    await _activeImport?.cancel();
    _remoteArtwork.dispose();
    _remoteLyrics.dispose();
    _db.dispose();
    super.dispose();
  }
}

final class _SqliteSyncOpStore implements SyncOpStore {
  _SqliteSyncOpStore(this._db);

  final Database _db;
  int _txDepth = 0;

  @override
  T runInTransaction<T>(T Function() action) {
    final savepoint = 'sp_sync_${_txDepth++}';
    _db.execute('SAVEPOINT $savepoint');
    try {
      final result = action();
      _db.execute('RELEASE SAVEPOINT $savepoint');
      return result;
    } catch (_) {
      try {
        _db.execute('ROLLBACK TO SAVEPOINT $savepoint');
        _db.execute('RELEASE SAVEPOINT $savepoint');
      } catch (_) {}
      rethrow;
    } finally {
      _txDepth--;
    }
  }

  @override
  Map<String, int> readVersionVector() {
    final rows = _db.select('SELECT device_id, max_seq FROM sync_vector');
    return {
      for (final row in rows) row['device_id'] as String: row['max_seq'] as int,
    };
  }

  @override
  int readLamportClock() {
    final rows = _db.select(
      "SELECT value FROM local_meta WHERE key = 'sync_lamport_clock'",
    );
    if (rows.isEmpty) return 0;
    return int.tryParse(rows.first['value'] as String) ?? 0;
  }

  @override
  void writeLamportClock(int value) {
    _db.execute(
      "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('sync_lamport_clock', ?)",
      ['$value'],
    );
  }

  @override
  int readLocalSeq(String localDeviceId) {
    final rows = _db.select(
      "SELECT value FROM local_meta WHERE key = 'sync_local_seq'",
    );
    if (rows.isEmpty) return 0;
    return int.tryParse(rows.first['value'] as String) ?? 0;
  }

  @override
  void writeLocalSeq(String localDeviceId, int seq) {
    _db.execute(
      "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('sync_local_seq', ?)",
      ['$seq'],
    );
  }

  @override
  bool hasOp(String originDeviceId, int seq) {
    final rows = _db.select(
      'SELECT 1 FROM sync_op_log WHERE origin_device_id = ? AND seq = ? LIMIT 1',
      [originDeviceId, seq],
    );
    return rows.isNotEmpty;
  }

  @override
  void putOp(SyncOp op) {
    _db.execute(
      'INSERT OR IGNORE INTO sync_op_log '
      '(origin_device_id, seq, lamport_ts, kind, entity_id, payload_json) '
      'VALUES (?, ?, ?, ?, ?, ?)',
      [
        op.originDeviceId,
        op.seq,
        op.lamportTs,
        op.kind.wire,
        op.entityId,
        jsonEncode(op.payload),
      ],
    );
  }

  @override
  List<SyncOp> readOpsAfter(Map<String, int> peerSeen) {
    final rows = _db.select(
      'SELECT origin_device_id, seq, lamport_ts, kind, entity_id, payload_json '
      'FROM sync_op_log ORDER BY origin_device_id, seq',
    );
    final result = <SyncOp>[];
    for (final row in rows) {
      final origin = row['origin_device_id'] as String;
      final seq = row['seq'] as int;
      if (seq <= (peerSeen[origin] ?? 0)) continue;
      final kind = SyncOpKind.tryParse(row['kind'] as String);
      if (kind == null) continue;
      final decoded = jsonDecode(row['payload_json'] as String);
      if (decoded is! Map<String, dynamic>) continue;
      result.add(
        SyncOp(
          originDeviceId: origin,
          seq: seq,
          lamportTs: row['lamport_ts'] as int,
          kind: kind,
          entityId: row['entity_id'] as String,
          payload: decoded,
        ),
      );
    }
    return result;
  }

  @override
  SyncLwwEntry? readLwwState(SyncOpKind kind, String entityId) {
    final rows = _db.select(
      'SELECT lamport_ts, origin_device_id, payload_json '
      'FROM sync_lww_state WHERE kind = ? AND entity_id = ?',
      [kind.wire, entityId],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    final decoded = jsonDecode(row['payload_json'] as String);
    if (decoded is! Map<String, dynamic>) return null;
    return SyncLwwEntry(
      kind: kind,
      entityId: entityId,
      lamportTs: row['lamport_ts'] as int,
      originDeviceId: row['origin_device_id'] as String,
      payload: decoded,
    );
  }

  @override
  void putLwwState(SyncLwwEntry entry) {
    _db.execute(
      '''
      INSERT INTO sync_lww_state (kind, entity_id, lamport_ts, origin_device_id, payload_json)
      VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(kind, entity_id) DO UPDATE SET
        lamport_ts = excluded.lamport_ts,
        origin_device_id = excluded.origin_device_id,
        payload_json = excluded.payload_json
      ''',
      [
        entry.kind.wire,
        entry.entityId,
        entry.lamportTs,
        entry.originDeviceId,
        jsonEncode(entry.payload),
      ],
    );
  }

  @override
  void writeVersionVectorEntry(String deviceId, int maxSeq) {
    _db.execute(
      '''
      INSERT INTO sync_vector (device_id, max_seq) VALUES (?, ?)
      ON CONFLICT(device_id) DO UPDATE SET max_seq = excluded.max_seq
      ''',
      [deviceId, maxSeq],
    );
  }

  @override
  List<SyncLwwEntry> readAllLwwState([SyncOpKind? kind]) {
    final rows = kind == null
        ? _db.select(
            'SELECT kind, entity_id, lamport_ts, origin_device_id, payload_json '
            'FROM sync_lww_state',
          )
        : _db.select(
            'SELECT kind, entity_id, lamport_ts, origin_device_id, payload_json '
            'FROM sync_lww_state WHERE kind = ?',
            [kind.wire],
          );
    final result = <SyncLwwEntry>[];
    for (final row in rows) {
      final parsedKind = SyncOpKind.tryParse(row['kind'] as String);
      if (parsedKind == null) continue;
      final decoded = jsonDecode(row['payload_json'] as String);
      if (decoded is! Map<String, dynamic>) continue;
      result.add(
        SyncLwwEntry(
          kind: parsedKind,
          entityId: row['entity_id'] as String,
          lamportTs: row['lamport_ts'] as int,
          originDeviceId: row['origin_device_id'] as String,
          payload: decoded,
        ),
      );
    }
    return result;
  }
}
