import 'dart:async';
import 'dart:math' show Random;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show Locale;

import '../artist_parser.dart';
import '../equalizer.dart';
import '../library.dart';
import '../local/audio_tag_writer.dart';
import '../local/local_library.dart';
import '../local/remote_lyrics.dart';
import '../lyrics.dart';
import '../network_proxy.dart';
import '../platform/android_sleep_timer.dart';
import '../platform/linux_window.dart';
import '../playback.dart';
import '../playback_rate.dart';
import '../session/session.dart';
import '../transfer/lan_sync_controller.dart';
import 'demo_audio.dart';

export '../playback.dart' show RepeatMode;

enum LibrarySection {
  library,
  favorites,
  // TODO(search): Implement multi-source track search and SoundCloud/YouTube
  // link download + audio conversion here.
  search,
  source,
  playlist,
  album,
  artist,
  settings,
}

enum CollectionMode { tracks, albums, artists, playlists }

typedef _TrackId = Object;

@immutable
final class ShellTrack {
  factory ShellTrack._(
    Track track, {
    required String album,
    required String source,
    String? sourceTitle,
    int? artwork,
  }) {
    final artists = track.effectiveArtists;
    final albumArtist = track.effectiveAlbumArtist;
    return ShellTrack._raw(
      track,
      album: album,
      source: source,
      sourceTitle: sourceTitle,
      artwork: artwork,
      artists: artists,
      artistKeys: Set.unmodifiable({
        for (final name in artists) normalizeArtistKey(name),
      }),
      albumArtist: albumArtist,
      albumKey:
          '${normalizeArtistKey(albumArtist)}\u0000${album.trim().toLowerCase()}',
    );
  }

  ShellTrack._raw(
    this._track, {
    required this.album,
    required this.source,
    this.sourceTitle,
    this.artwork,
    required this.artists,
    required this.artistKeys,
    required this.albumArtist,
    required this.albumKey,
  }) : id = _track.identity;

  final Track _track;
  final String album, source;
  final String? sourceTitle;
  final int? artwork;
  final List<String> artists;
  final Set<String> artistKeys;
  final String albumArtist;
  final String albumKey;

  final Object id;
  String get title => _track.title;
  String get artist => _track.artist;
  Duration get duration => _track.duration;
  String? get localPath => _track.localPath;

  String get storageKey =>
      _track.localPath ?? '${_track.chatId}:${_track.messageId}';
}

/// Localized copy displayed in Android's sleep timer notification.
@immutable
final class SleepTimerNotificationStrings {
  const SleepTimerNotificationStrings({
    this.title = 'Sleep timer',
    this.countdownBody = 'Stops at {time}',
    this.endOfTrackBody = 'Stops after current track',
    this.cancelLabel = 'Cancel',
  });

  final String title;
  final String countdownBody;
  final String endOfTrackBody;
  final String cancelLabel;

  @override
  bool operator ==(Object other) =>
      other is SleepTimerNotificationStrings &&
      other.title == title &&
      other.countdownBody == countdownBody &&
      other.endOfTrackBody == endOfTrackBody &&
      other.cancelLabel == cancelLabel;

  @override
  int get hashCode =>
      Object.hash(title, countdownBody, endOfTrackBody, cancelLabel);
}

/// Projects one playback controller and connected local/Telegram catalogs into the UI.
final class ShellController extends ChangeNotifier {
  ShellController({
    required PlaybackController playback,
    LocalLibraryController? localLibrary,
    this.linuxWindow,
    LanSyncController? lanSync,
    LyricsResolver? lyricsResolver,
    MusicSession? session,
    this.demo = false,
    AmbientArtworkPrefs? ambientArtworkOverride,
    AccentPrefs? accentOverride,
    CrossfadePrefs? crossfadeOverride,
    EqualizerPrefs? equalizerOverride,
    NetworkProxyPrefs? networkProxyOverride,
    ValueChanged<NetworkProxyPrefs>? onNetworkProxyChanged,
    Future<bool> Function(
      String path, {
      String? title,
      String? artist,
      bool forceCleanCopy,
    })?
    onShareFile,
    SleepTimerNotifier? sleepTimerNotifier,
  }) : _playback = playback,
       _localLibrary = localLibrary,
       _lanSync = lanSync,
       _lyricsResolver = lyricsResolver ?? localLibrary,
       _session = session,
       _ambientArtworkOverride = ambientArtworkOverride,
       _accentOverride = accentOverride,
       _crossfadeOverride = crossfadeOverride,
       _equalizerOverride = equalizerOverride,
       _networkProxyOverride = networkProxyOverride,
       _onNetworkProxyChanged = onNetworkProxyChanged,
       _onShareFile = onShareFile,
       _sleepTimerNotifier = sleepTimerNotifier,
       _tracks = demo ? _demoTracks() : const [],
       _state = playback.state {
    ambientArtwork.value =
        ambientArtworkOverride ??
        localLibrary?.ambientArtworkPrefs ??
        const AmbientArtworkPrefs();
    accent.value =
        accentOverride ?? localLibrary?.accentPrefs ?? const AccentPrefs();
    crossfade.value =
        crossfadeOverride ??
        localLibrary?.crossfadePrefs ??
        const CrossfadePrefs();
    uiScale.value = normalizeUiScale(localLibrary?.uiScale ?? 1.0);
    _playback.setCrossfade(crossfade.value.duration);
    equalizer.value =
        equalizerOverride ?? localLibrary?.equalizerPrefs ?? EqualizerPrefs();
    _playback.setEqualizer(equalizer.value);
    if (localLibrary != null) {
      if (localLibrary.duckingVolumePercent case final percent?) {
        _run(_playback.setDuckingVolumePercent(percent));
      }
      _playback.setShuffle(localLibrary.shuffle);
      _playback.setRepeat(localLibrary.repeat);
      final rate = normalizePlaybackRate(localLibrary.playbackRate);
      if (rate != playback.state.playbackRate) {
        _run(_playback.setPlaybackRate(rate));
      }
    }
    networkProxy.value =
        networkProxyOverride ??
        localLibrary?.networkProxyPrefs ??
        const NetworkProxyPrefs();
    _onNetworkProxyChanged?.call(networkProxy.value);
    if (demo) {
      _sources = _demoSources;
      for (final index in [2, 4, 7]) {
        final track = _tracks[index];
        _favorites[track.id] = track;
      }
      _playlists['nightRoutes'] = {
        for (final index in [0, 2, 4, 6, 9]) _tracks[index].id,
      };
      _playlists['focus'] = {
        for (final index in [1, 3, 5, 7, 8]) _tracks[index].id,
      };
      _indexGroupTitles();
      _run(_seedDemo());
    }
    _rebuildLibrary(notify: false);
    _readPlayback(playback.state, initial: true);
    _playbackChanges = playback.changes.listen(_readPlayback);
    _sleepTimerNotifier?.setHandlers(
      onCancelRequested: cancelSleepTimer,
      onOpenPlayerRequested: () => onOpenPlayerRequested?.call(),
    );
    _localLibrary?.addListener(_onLibraryChanged);
    _localLibrary?.addFilesDeletedListener(_onLocalFilesDeleted);
    _lyricsResolver?.addListener(_onLyricsConfigChanged);
    _lastLyricsRevision = localLibrary?.lyricsRevision ?? 0;
    _session?.addListener(_onLibraryChanged);
  }

  final PlaybackController _playback;
  final LocalLibraryController? _localLibrary;
  final LinuxWindowController? linuxWindow;
  final LanSyncController? _lanSync;
  final LyricsResolver? _lyricsResolver;
  final MusicSession? _session;
  final AmbientArtworkPrefs? _ambientArtworkOverride;
  final AccentPrefs? _accentOverride;
  final CrossfadePrefs? _crossfadeOverride;
  final EqualizerPrefs? _equalizerOverride;
  final NetworkProxyPrefs? _networkProxyOverride;
  final ValueChanged<NetworkProxyPrefs>? _onNetworkProxyChanged;
  final Future<bool> Function(
    String path, {
    String? title,
    String? artist,
    bool forceCleanCopy,
  })?
  _onShareFile;
  final SleepTimerNotifier? _sleepTimerNotifier;
  final bool demo;
  VoidCallback? onOpenPlayerRequested;
  SleepTimerNotificationStrings _sleepTimerStrings =
      const SleepTimerNotificationStrings();
  LanSyncController? get lanSync => _lanSync;
  late final StreamSubscription<PlaybackSnapshot> _playbackChanges;
  PlaybackSnapshot _state;
  bool _disposed = false;
  bool _deletingLocalFiles = false;
  bool _sessionReady = false;
  List<ShellTrack> _tracks;
  List<Track> _telegramCatalog = const [];
  List<Track> _localCatalog = const [];
  Set<String> _localTrackPaths = const {};
  List<LocalFolder> _localFolders = const [];
  Set<String> _localFavoritePaths = const {};
  List<UserPlaylist> _localPlaylists = const [];
  List<DuplicateGroup> _localDuplicateGroups = const [];
  final _sourceTitles = <String, String>{};
  final _albumTitles = <String, String>{};
  final _artistTitles = <String, String>{};
  List<String> _sources = const [];
  SourceChat? _source;
  final _favorites = <_TrackId, ShellTrack>{};
  final _playlists = <String, Set<_TrackId>>{};
  final position = ValueNotifier(Duration.zero);
  List<ShellTrack> _visible = const [];
  final _groupTracks = <(LibrarySection, String), List<ShellTrack>>{};
  List<ShellTrack> _upcoming = const [];
  ShellTrack? _current;
  bool _miniPlayerDismissed = false;
  _TrackId? _selectedId;
  var _section = LibrarySection.library;
  String? _sectionValue;
  var _mode = CollectionMode.tracks;
  var _query = '';
  String? _activePlaylistId;
  final _random = Random();
  final localeOverride = ValueNotifier<Locale?>(null);
  final uiScale = ValueNotifier<double>(1.0);
  final ambientArtwork = ValueNotifier<AmbientArtworkPrefs>(
    const AmbientArtworkPrefs(),
  );
  final accent = ValueNotifier<AccentPrefs>(const AccentPrefs());
  final crossfade = ValueNotifier<CrossfadePrefs>(const CrossfadePrefs());
  final equalizer = ValueNotifier<EqualizerPrefs>(EqualizerPrefs());
  final sleepTimerRemaining = ValueNotifier<Duration?>(null);
  final sleepTimerEndOfTrack = ValueNotifier<bool>(false);
  Timer? _sleepTimer;
  DateTime? _sleepDeadline;
  bool get hasSleepTimer =>
      sleepTimerRemaining.value != null || sleepTimerEndOfTrack.value;
  final networkProxy = ValueNotifier<NetworkProxyPrefs>(
    const NetworkProxyPrefs(),
  );
  final lyrics = ValueNotifier<LyricsViewState>(const LyricsViewState());
  Timer? _eqSaveTimer;
  String? _activeLyricsKey;
  int _lyricsRequestGen = 0;
  int _lastLyricsRevision = 0;

  bool get isPlaying => _state.status == PlaybackStatus.playing;
  bool get isLoading => _state.isLoading;
  bool get hasPlaybackError => _state.error != null;
  bool get canSeek => _state.canSeek;
  Duration get playbackDuration => _state.duration;
  bool get shuffle => _state.shuffle;
  RepeatMode get repeat => _state.repeat;
  double get volume => _state.volume;
  int? get duckingVolumePercent => _playback.duckingVolumePercent;
  double get playbackRate => _state.playbackRate;
  ShellTrack? get current => _current;
  bool get miniPlayerVisible => _current != null && !_miniPlayerDismissed;
  bool get canPrevious => _state.canPrevious || _state.canSeek;
  bool get canNext => _state.canNext;
  bool get remoteLyricsEnabled =>
      demo || (_lyricsResolver?.remoteLyricsEnabled ?? false);
  Object? get selectedId => _selectedId;
  LibrarySection get section => _section;
  String? get sectionValue => _sectionValue;
  CollectionMode get mode => _mode;
  String get query => _query;
  List<ShellTrack> get visibleTracks => _visible;
  List<ShellTrack> get allTracks => List.unmodifiable(_tracks);

  String? albumTitle(String key) => _albumTitles[key];
  String? artistTitle(String key) => _artistTitles[key];

  List<ShellTrack> tracksInGroup(
    LibrarySection section,
    String value,
  ) => _groupTracks.putIfAbsent((section, value), () {
    final filtered = switch (section) {
      LibrarySection.album => _tracks.where((track) => track.albumKey == value),
      LibrarySection.artist =>
        value.isEmpty
            ? _tracks.where((track) => track.artists.isEmpty)
            : _tracks.where((track) => track.artistKeys.contains(value)),
      _ => throw ArgumentError.value(section, 'section', 'Not a track group'),
    };
    return List.unmodifiable(filtered);
  });

  List<ShellTrack> get upcoming => _upcoming;
  List<String> get sources => _sources;
  SourceChat? get selectedChat => _source;
  List<String> get playlists {
    final local = _localLibrary;
    if (!demo && local != null) {
      return List.unmodifiable([
        for (final playlist in local.userPlaylists) playlist.id,
      ]);
    }
    return _playlists.keys.toList(growable: false);
  }

  String? playlistTitle(String id) {
    final local = _localLibrary;
    if (!demo && local != null) {
      for (final playlist in local.userPlaylists) {
        if (playlist.id == id) return playlist.name;
      }
    }
    return null;
  }

  List<ShellTrack> playlistTracks(String id) {
    final local = _localLibrary;
    if (!demo && local != null) {
      UserPlaylist? target;
      for (final playlist in local.userPlaylists) {
        if (playlist.id == id) {
          target = playlist;
          break;
        }
      }
      if (target == null) return const [];
      final byKey = <String, ShellTrack>{
        for (final track in _tracks) track.storageKey: track,
      };
      return List.unmodifiable([
        for (final key in target.trackKeys) ?byKey[key],
      ]);
    }
    final ids = _playlists[id];
    if (ids == null) return const [];
    return List.unmodifiable([
      for (final track in _tracks)
        if (ids.contains(track.id)) track,
    ]);
  }

  bool isTrackInPlaylist(String playlistId, ShellTrack track) {
    final local = _localLibrary;
    if (!demo && local != null) {
      for (final playlist in local.userPlaylists) {
        if (playlist.id == playlistId) {
          return playlist.trackKeys.contains(track.storageKey);
        }
      }
      return false;
    }
    return _playlists[playlistId]?.contains(track.id) ?? false;
  }

  bool get canManagePlaylists => demo || _localLibrary != null;

  String? createPlaylist(String name, {ShellTrack? initialTrack}) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return null;
    final local = _localLibrary;
    if (!demo && local != null) {
      return local
          .createPlaylist(trimmed, initialTrackKey: initialTrack?.storageKey)
          ?.id;
    }
    if (!demo) return null;
    final id = trimmed;
    _playlists.putIfAbsent(id, () => <_TrackId>{});
    if (initialTrack != null) _playlists[id]!.add(initialTrack.id);
    notifyListeners();
    return id;
  }

  void renamePlaylist(String playlistId, String name) {
    final local = _localLibrary;
    if (!demo && local != null) {
      local.renamePlaylist(playlistId, name);
    }
  }

  void deletePlaylist(String playlistId) {
    final local = _localLibrary;
    if (!demo && local != null) {
      if (_section == LibrarySection.playlist && _sectionValue == playlistId) {
        _section = LibrarySection.library;
        _sectionValue = null;
        _mode = CollectionMode.playlists;
      }
      local.deletePlaylist(playlistId);
      return;
    }
    if (_playlists.remove(playlistId) != null) {
      if (_section == LibrarySection.playlist && _sectionValue == playlistId) {
        _section = LibrarySection.library;
        _sectionValue = null;
        _mode = CollectionMode.playlists;
      }
      _refreshVisible();
      notifyListeners();
    }
  }

  void addTracksToPlaylist(String playlistId, Iterable<ShellTrack> tracks) {
    final local = _localLibrary;
    if (!demo && local != null) {
      local.addTracksToPlaylist(
        playlistId,
        tracks.map((track) => track.storageKey),
      );
      return;
    }
    var changed = false;
    final bucket = _playlists[playlistId];
    if (bucket != null) {
      for (final track in tracks) {
        if (bucket.add(track.id)) changed = true;
      }
    }
    if (changed) {
      if (_section == LibrarySection.playlist && _sectionValue == playlistId) {
        _refreshVisible();
      }
      notifyListeners();
    }
  }

  void removeFromPlaylist(String playlistId, ShellTrack track) {
    final local = _localLibrary;
    if (!demo && local != null) {
      local.removeTrackFromPlaylist(playlistId, track.storageKey);
      return;
    }
    if (_playlists[playlistId]?.remove(track.id) ?? false) {
      if (_section == LibrarySection.playlist && _sectionValue == playlistId) {
        _refreshVisible();
      }
      notifyListeners();
    }
  }

  void removeTracksFromPlaylist(
    String playlistId,
    Iterable<ShellTrack> tracks,
  ) {
    for (final track in tracks) {
      removeFromPlaylist(playlistId, track);
    }
  }

  bool isPlaylistActive(String playlistId) {
    if (_activePlaylistId != playlistId) return false;
    final current = _current;
    if (current == null) return false;
    return playlistTracks(playlistId).any((item) => item.id == current.id);
  }

  void togglePlaylistPlayback(String playlistId) {
    if (isPlaylistActive(playlistId)) {
      togglePlayback();
      return;
    }
    playPlaylist(playlistId, shuffle: _state.shuffle);
  }

  void togglePlaylistShuffle(String playlistId) {
    if (isPlaylistActive(playlistId)) {
      toggleShuffle();
      return;
    }
    playPlaylist(playlistId, shuffle: true);
  }

  void playPlaylist(
    String playlistId, {
    bool shuffle = false,
    int? initialIndex,
  }) {
    final tracks = playlistTracks(playlistId);
    if (tracks.isEmpty) return;
    _activePlaylistId = playlistId;
    if (shuffle) {
      _playback.setShuffle(true);
    }
    final index = initialIndex == null
        ? (_playback.state.shuffle ? _random.nextInt(tracks.length) : 0)
        : initialIndex.clamp(0, tracks.length - 1);
    _run(_playback.setQueue(tracks.map(_playable), index: index));
  }

  bool get hasTracks => _tracks.isNotEmpty;
  bool get hasSources => _sources.isNotEmpty;
  List<DuplicateGroup> get pendingDuplicateGroups =>
      !demo && _localLibrary != null ? _localDuplicateGroups : const [];

  void keepDuplicateGroup(DuplicateGroup group) =>
      _localLibrary?.keepDuplicateGroup(group);

  void keepOnlyDuplicateCandidate(DuplicateGroup group, String keepPath) =>
      _localLibrary?.keepOnlyDuplicateCandidate(group, keepPath);

  bool canRemoveLocalTrack(ShellTrack track) =>
      !demo &&
      track._track.isLocal &&
      _localTrackPaths.contains(track.localPath);

  void removeLocalTracks(Set<String> paths) {
    if (!demo) _localLibrary?.removeTracks(paths);
  }

  Future<({int deleted, int failed})> deleteLocalFiles(
    Set<String> paths,
  ) async {
    final local = _localLibrary;
    if (_disposed || demo || local == null || _deletingLocalFiles) {
      return (deleted: 0, failed: paths.length);
    }
    _deletingLocalFiles = true;
    try {
      return await local.deleteLocalFiles(paths);
    } finally {
      _deletingLocalFiles = false;
    }
  }

  bool canEditTrack(ShellTrack track) =>
      !demo && track.localPath != null && _localLibrary != null;

  bool hasCustomArtwork(ShellTrack track) {
    final path = track.localPath;
    if (path == null || _localLibrary == null) return false;
    return _localLibrary.hasCustomArtwork(path);
  }

  Future<Uint8List?> resolveTrackArtworkBytes(ShellTrack track) async {
    final local = _localLibrary;
    if (local == null) return null;
    return local.resolveTrackArtwork(track._track, priority: true);
  }

  Future<void> updateTrackMetadata(
    ShellTrack track, {
    required String title,
    required String artist,
    Uint8List? artworkBytes,
    bool clearArtwork = false,
  }) async {
    final path = track.localPath;
    final local = _localLibrary;
    if (path == null || local == null) return;
    await local.updateTrackMetadata(
      path: path,
      title: title,
      artist: artist,
      artworkBytes: artworkBytes,
      clearArtwork: clearArtwork,
    );
    for (final updated in local.tracks) {
      if (updated.localPath == path) {
        _playback.refreshTrackMetadata(updated);
        break;
      }
    }
  }

  Future<void> updateBatchTrackMetadata(
    Iterable<ShellTrack> tracks, {
    String? artist,
    Uint8List? artworkBytes,
    bool clearArtwork = false,
  }) async {
    for (final track in tracks) {
      if (!canEditTrack(track)) continue;
      await updateTrackMetadata(
        track,
        title: track.title,
        artist: artist ?? track.artist,
        artworkBytes: artworkBytes,
        clearArtwork: clearArtwork,
      );
    }
  }

  bool canShareTrack(ShellTrack track) {
    if (demo || _onShareFile == null) return false;
    final path = track.localPath;
    if (path != null && path.isNotEmpty) return true;
    return defaultTargetPlatform != TargetPlatform.android && _session != null;
  }

  /// Opens the Android system share sheet or copies the audio file to the
  /// desktop clipboard.
  Future<({bool ok, String? copiedText})> shareTrack(ShellTrack track) async {
    final shareFile = _onShareFile;
    if (demo || shareFile == null) {
      return (ok: false, copiedText: null);
    }
    var path = track.localPath;
    if ((path == null || path.isEmpty) &&
        defaultTargetPlatform != TargetPlatform.android) {
      final session = _session;
      if (session != null) {
        try {
          path = await _downloadTelegramTrack(session, track._track);
        } catch (_) {
          return (ok: false, copiedText: null);
        }
      }
    }
    if (path == null || path.isEmpty || _disposed) {
      return (ok: false, copiedText: null);
    }
    final isTelegramCache = !track._track.isLocal;
    String? stagedTaggedPath;
    try {
      final local = _localLibrary;
      final customArtwork = local != null && local.hasCustomArtwork(path)
          ? await local.readCustomArtwork(path)
          : null;
      final stripArtwork =
          customArtwork == null && local != null && local.isCoverCleared(path);
      var artworkToBake = customArtwork;
      if (artworkToBake == null &&
          !stripArtwork &&
          local != null &&
          local.isKnownNoEmbedded(path)) {
        artworkToBake = await local.readCachedRemoteArtwork(
          title: track.title,
          artist: track.artist,
          album: track.album,
        );
      }
      final hasOverride = local != null && local.hasTrackOverride(path);
      if (hasOverride ||
          artworkToBake != null ||
          stripArtwork ||
          isTelegramCache) {
        stagedTaggedPath = await stageTaggedAudioCopy(
          path,
          title: track.title.isEmpty ? null : track.title,
          artist: track.artist.isEmpty ? null : track.artist,
          album: track.album.isEmpty ? null : track.album,
          artworkBytes: artworkToBake,
          stripArtwork: stripArtwork,
        );
      }
      if (_disposed) return (ok: false, copiedText: null);
      final sharePath = stagedTaggedPath ?? path;
      final useCleanCopy = isTelegramCache || stagedTaggedPath != null;
      final shared = await shareFile(
        sharePath,
        title: track.title,
        artist: track.artist,
        forceCleanCopy: useCleanCopy,
      );
      if (!shared) return (ok: false, copiedText: null);
      if (defaultTargetPlatform == TargetPlatform.android) {
        return (ok: true, copiedText: null);
      }
      final basename = _fileBasename(path);
      final label = (useCleanCopy || basename.startsWith('sone-transfer-'))
          ? buildReadableAudioFileName(
              extension: _fileExtension(basename),
              title: track.title,
              artist: track.artist,
              fallbackStem: _fileStem(basename),
            )
          : basename;
      return (ok: true, copiedText: label);
    } finally {
      if (stagedTaggedPath != null) {
        await deleteTempTaggedFile(stagedTaggedPath);
      }
    }
  }

  static String _fileBasename(String path) {
    final slash = path.lastIndexOf('/');
    final winSlash = path.lastIndexOf('\\');
    final split = slash > winSlash ? slash : winSlash;
    return split >= 0 ? path.substring(split + 1) : path;
  }

  static String _fileExtension(String basename) {
    final dot = basename.lastIndexOf('.');
    return dot > 0 ? basename.substring(dot) : '';
  }

  static String _fileStem(String basename) {
    final dot = basename.lastIndexOf('.');
    return dot > 0 ? basename.substring(0, dot) : basename;
  }

  void setLocaleOverride(Locale? locale) {
    if (localeOverride.value == locale) return;
    localeOverride.value = locale;
  }

  void setUiScale(double scale) {
    final normalized = normalizeUiScale(scale);
    if (uiScale.value == normalized) return;
    uiScale.value = normalized;
    final local = _localLibrary;
    if (local != null) unawaited(local.setUiScale(normalized));
  }

  void zoomIn() => setUiScale(uiScale.value + kUiScaleStep);

  void zoomOut() => setUiScale(uiScale.value - kUiScaleStep);

  void resetUiScale() => setUiScale(1.0);

  void setAmbientArtwork({
    bool? enabled,
    bool? onMain,
    bool? inMiniPlayer,
    bool? inPlayer,
  }) {
    final next = ambientArtwork.value.copyWith(
      enabled: enabled,
      onMain: onMain,
      inMiniPlayer: inMiniPlayer,
      inPlayer: inPlayer,
    );
    if (ambientArtwork.value == next) return;
    ambientArtwork.value = next;
    if (_ambientArtworkOverride == null) {
      unawaited(_localLibrary?.setAmbientArtworkPrefs(next));
    }
    notifyListeners();
  }

  void setAccent({AccentColorPreset? preset, bool? followArtwork}) {
    final next = accent.value.copyWith(
      preset: preset,
      followArtwork: followArtwork,
    );
    if (accent.value == next) return;
    accent.value = next;
    if (_accentOverride == null) {
      unawaited(_localLibrary?.setAccentPrefs(next));
    }
    notifyListeners();
  }

  void setCrossfade({bool? enabled, int? durationSeconds}) {
    final next = crossfade.value.copyWith(
      enabled: enabled,
      durationSeconds: durationSeconds,
    );
    if (crossfade.value == next) return;
    crossfade.value = next;
    _playback.setCrossfade(next.duration);
    if (_crossfadeOverride == null) {
      unawaited(_localLibrary?.setCrossfadePrefs(next));
    }
    notifyListeners();
  }

  void setDuckingVolumePercent(int percent, {bool persist = true}) {
    final previous = duckingVolumePercent;
    if (previous == null) return;
    final next = percent.clamp(0, 100);
    if (previous != next) {
      _run(_playback.setDuckingVolumePercent(next));
      notifyListeners();
    }
    if (persist) _localLibrary?.setDuckingVolumePercent(next);
  }

  void setNetworkProxy(NetworkProxyPrefs prefs) {
    final next = prefs.normalized();
    if (networkProxy.value == next) return;
    networkProxy.value = next;
    _onNetworkProxyChanged?.call(next);
    if (_networkProxyOverride == null) {
      unawaited(_localLibrary?.setNetworkProxyPrefs(next));
    }
    notifyListeners();
  }

  void _updateEqualizer(EqualizerPrefs next, {bool persistImmediately = true}) {
    if (equalizer.value == next) return;
    equalizer.value = next;
    _playback.setEqualizer(next);
    if (_equalizerOverride == null) {
      if (persistImmediately) {
        _eqSaveTimer?.cancel();
        _eqSaveTimer = null;
        unawaited(_localLibrary?.setEqualizerPrefs(next));
      } else {
        _eqSaveTimer?.cancel();
        _eqSaveTimer = Timer(const Duration(milliseconds: 280), () {
          _eqSaveTimer = null;
          if (_disposed) return;
          unawaited(_localLibrary?.setEqualizerPrefs(equalizer.value));
        });
      }
    }
  }

  void setEqualizerEnabled(bool enabled) =>
      _updateEqualizer(equalizer.value.setEnabled(enabled));

  void setEqualizerBand(int index, double db) => _updateEqualizer(
    equalizer.value.withBand(index, db),
    persistImmediately: false,
  );

  void setEqualizerFiveBand(int group, double db) => _updateEqualizer(
    equalizer.value.withFiveBand(group, db),
    persistImmediately: false,
  );

  void setEqualizerPreamp(double db) => _updateEqualizer(
    equalizer.value.withPreamp(db),
    persistImmediately: false,
  );

  void selectEqualizerPreset(String id) =>
      _updateEqualizer(equalizer.value.selectPreset(id));

  void saveCustomEqualizerPreset(String name) =>
      _updateEqualizer(equalizer.value.saveCustomPreset(name));

  void deleteCustomEqualizerPreset(String id) =>
      _updateEqualizer(equalizer.value.deleteCustomPreset(id));

  void resetEqualizer() => _updateEqualizer(equalizer.value.reset());

  bool isLocalSource(String source) => source.startsWith('local:');

  LocalFolder? localFolderForSource(String source) {
    for (final folder in _localFolders) {
      if (folder.sourceKey == source) return folder;
    }
    return null;
  }

  /// Real source titles are literal text; demo keys are localized in the view.
  String? sourceTitle(String source) => _sourceTitles[source];

  bool isTransferredSource(String source) {
    final folder = localFolderForSource(source);
    return folder != null &&
        _localLibrary?.isTransferredFolder(folder.path) == true;
  }

  void setScope(LibrarySection section, [String? value]) {
    if (_section == section && _sectionValue == value) return;
    _section = section;
    _sectionValue = value;
    _mode = CollectionMode.tracks;
    _refreshVisible();
    notifyListeners();
  }

  void setMode(CollectionMode mode) {
    if (_mode == mode) return;
    _mode = mode;
    notifyListeners();
  }

  void setQuery(String query) {
    if (_query == query) return;
    _query = query;
    _refreshVisible();
    notifyListeners();
  }

  void select(ShellTrack track) {
    if (_selectedId == track.id) return;
    _selectedId = track.id;
    notifyListeners();
  }

  bool isFavorite(ShellTrack track) =>
      _favorites.containsKey(track.id) ||
      _localFavoritePaths.contains(track.localPath);

  void toggleFavorite(ShellTrack track) {
    final path = track.localPath;
    final local = _localLibrary;
    if (!demo && path != null && local != null) {
      local.setFavorite(path, !isFavorite(track));
      return;
    }
    if (_favorites.remove(track.id) == null) _favorites[track.id] = track;
    if (_section == LibrarySection.favorites) _refreshVisible();
    notifyListeners();
  }

  void setTracksFavorite(Iterable<ShellTrack> tracks, bool favorite) {
    final local = _localLibrary;
    var memoryChanged = false;
    for (final track in tracks) {
      final path = track.localPath;
      if (!demo && path != null && local != null) {
        local.setFavorite(path, favorite);
      } else if (favorite) {
        if (!_favorites.containsKey(track.id)) {
          _favorites[track.id] = track;
          memoryChanged = true;
        }
      } else if (_favorites.remove(track.id) != null) {
        memoryChanged = true;
      }
    }
    if (memoryChanged) {
      if (_section == LibrarySection.favorites) _refreshVisible();
      notifyListeners();
    }
  }

  Stream<List<int>> exportLocalLibrary() {
    final queue = _playback.snapshotQueue();
    return _localLibrary!.exportLibrary(
      queue: [for (final track in queue.tracks) track.localPath ?? ''],
      queueIndex: queue.index < 0 ? null : queue.index,
      positionMs: queue.position.inMilliseconds,
    );
  }

  ({
    Stream<List<int>> head,
    Stream<List<int>> Function(Uint8List request) tail,
    Future<LibraryTransferSummary> summary,
  })
  exportLocalLibraryDelta({
    void Function(LibraryTransferProgress progress)? onProgress,
  }) {
    final queue = _playback.snapshotQueue();
    return _localLibrary!.exportLibraryDelta(
      queue: [for (final track in queue.tracks) track.localPath ?? ''],
      queueIndex: queue.index < 0 ? null : queue.index,
      positionMs: queue.position.inMilliseconds,
      onProgress: onProgress,
    );
  }

  Future<LibraryTransferSummary> importLocalLibrary(
    Stream<List<int>> data,
    bool Function() isCancelled, {
    void Function(LibraryTransferProgress progress)? onProgress,
  }) async {
    final local = _localLibrary!;
    final imported = await local.importLibrary(
      data,
      isCancelled: isCancelled,
      onProgress: onProgress,
    );
    _applyImportedLibrary(local, imported, isCancelled);
    return imported.summary;
  }

  Future<LibraryTransferSummary> importLocalLibraryDelta(
    Stream<List<int>> head,
    Future<Stream<List<int>>> Function(
      Future<List<int>> Function() buildRequest,
    )
    requestBlobs,
    bool Function() isCancelled, {
    void Function(LibraryTransferProgress progress)? onProgress,
  }) async {
    final local = _localLibrary!;
    final imported = await local.importLibraryDelta(
      head,
      requestBlobs,
      isCancelled: isCancelled,
      onProgress: onProgress,
    );
    _applyImportedLibrary(local, imported, isCancelled);
    return imported.summary;
  }

  void _applyImportedLibrary(
    LocalLibraryController local,
    ({
      List<String> touchedTracks,
      List<String> favorites,
      List<String> queue,
      int? queueIndex,
      int positionMs,
      LibraryTransferSummary summary,
    })
    imported,
    bool Function() isCancelled,
  ) {
    if (_disposed || isCancelled()) return;
    final queue = <PlayableTrack>[];
    var selected = 0;
    for (var i = 0; i < imported.queue.length; i++) {
      final track = local.trackForPath(imported.queue[i]);
      if (track == null) continue;
      if (i == imported.queueIndex) selected = queue.length;
      queue.add(_playable(_project(track)));
    }
    if (queue.isEmpty) {
      final touched = imported.touchedTracks.toSet();
      final updates = <Object, Track>{};
      for (final entry in _playback.snapshotQueue().tracks) {
        final path = entry.localPath;
        if (path == null || !touched.contains(path)) continue;
        if (local.trackForPath(path) case final track?) {
          updates[track.identity] = track;
        }
      }
      _playback.refreshQueueMetadata(updates);
      return;
    }
    _activePlaylistId = null;
    // Audio-engine failures surface in the player, not as a failed transfer
    // after the catalog and media have already been committed.
    _run(
      _playback.restoreQueue(
        queue,
        index: selected,
        position: Duration(milliseconds: imported.positionMs),
      ),
    );
  }

  void addToPlaylist(String playlist, ShellTrack track) =>
      addTracksToPlaylist(playlist, [track]);

  void playTrack(ShellTrack track, {List<ShellTrack>? groupTracks}) {
    _activePlaylistId =
        groupTracks == null && _section == LibrarySection.playlist
        ? _sectionValue
        : null;
    final tracks = groupTracks ?? _visible;
    final place = tracks.indexWhere((entry) => entry.id == track.id);
    final entries = place < 0 ? [track] : tracks;
    _run(
      _playback.setQueue(entries.map(_playable), index: place < 0 ? 0 : place),
    );
  }

  String? get currentLocalPath => _playback.state.track?.localPath;

  void playExternalTrack(Track track) {
    final path = track.localPath;
    if (path == null || path.isEmpty) return;
    _activePlaylistId = null;
    _run(
      _playback.setQueue([PlayableTrack(track, () async => path)], index: 0),
    );
  }

  void addToQueue(ShellTrack track, {bool playNext = false}) =>
      _run(_playback.addToQueue(_playable(track), playNext: playNext));

  void addTracksToQueue(Iterable<ShellTrack> tracks, {bool playNext = false}) {
    final ordered = playNext ? tracks.toList().reversed : tracks;
    for (final track in ordered) {
      addToQueue(track, playNext: playNext);
    }
  }

  void moveUpcoming(int from, int to) => _playback.moveUpcoming(from, to);

  void removeUpcoming(int index) => _playback.removeUpcoming(index);

  void playUpcoming(int index) => _run(_playback.playUpcoming(index));

  void togglePlayback() => _run(_playback.toggle());

  void setSleepTimer(Duration duration) {
    if (_disposed || duration <= Duration.zero) {
      cancelSleepTimer();
      return;
    }
    _sleepTimer?.cancel();
    _playback.setStopAfterCurrentTrack(false);
    sleepTimerEndOfTrack.value = false;
    _sleepDeadline = DateTime.now().add(duration);
    sleepTimerRemaining.value = duration;
    _syncSleepTimerNotification();
    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final deadline = _sleepDeadline;
      if (_disposed || deadline == null) {
        cancelSleepTimer();
        return;
      }
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        _triggerSleepPause();
      } else {
        sleepTimerRemaining.value = remaining;
      }
    });
    notifyListeners();
  }

  void setSleepTimerEndOfTrack() {
    if (_disposed) return;
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepDeadline = null;
    sleepTimerRemaining.value = null;
    _playback.setStopAfterCurrentTrack(true);
    sleepTimerEndOfTrack.value = _playback.stopAfterCurrentTrack;
    _syncSleepTimerNotification();
    notifyListeners();
  }

  void cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepDeadline = null;
    sleepTimerRemaining.value = null;
    _playback.setStopAfterCurrentTrack(false);
    sleepTimerEndOfTrack.value = false;
    _syncSleepTimerNotification();
    if (!_disposed) notifyListeners();
  }

  void setSleepTimerNotificationStrings(SleepTimerNotificationStrings strings) {
    if (_disposed || _sleepTimerStrings == strings) return;
    _sleepTimerStrings = strings;
    if (hasSleepTimer) _syncSleepTimerNotification();
  }

  void _syncSleepTimerNotification() {
    final notifier = _sleepTimerNotifier;
    if (_disposed || notifier == null) return;
    final deadline = _sleepDeadline;
    final strings = _sleepTimerStrings;
    if (deadline != null) {
      unawaited(
        notifier.showCountdown(
          deadline: deadline,
          title: strings.title,
          body: strings.countdownBody,
          cancelLabel: strings.cancelLabel,
        ),
      );
    } else if (sleepTimerEndOfTrack.value) {
      unawaited(
        notifier.showEndOfTrack(
          title: strings.title,
          body: strings.endOfTrackBody,
          cancelLabel: strings.cancelLabel,
        ),
      );
    } else {
      unawaited(notifier.cancel());
    }
  }

  void _triggerSleepPause() {
    cancelSleepTimer();
    if (!_disposed) {
      _run(_playback.pause());
    }
  }

  void dismissMiniPlayer() {
    if (!miniPlayerVisible) return;
    _miniPlayerDismissed = true;
    _run(_playback.stop());
    notifyListeners();
  }

  void seek(Duration target) => _run(_playback.seek(target));

  void refreshLyrics() => _resolveCurrentLyrics(forceRefresh: true);

  void _onLyricsConfigChanged() {
    if (_disposed) return;
    if ((_lyricsResolver?.remoteLyricsEnabled ?? false) &&
        lyrics.value.status == LyricsLoadStatus.networkDisabled) {
      _resolveCurrentLyrics(forceRefresh: false, ignoreSameKey: true);
    }
  }

  String _lyricsTrackKey(ShellTrack track) =>
      '${track.storageKey}|${track.title}|${track.artist}|${track.album}';

  void _resolveCurrentLyrics({
    bool forceRefresh = false,
    bool ignoreSameKey = false,
  }) {
    if (_disposed) return;
    final track = _current;
    if (track == null) {
      _lyricsRequestGen++;
      _activeLyricsKey = null;
      if (lyrics.value.status != LyricsLoadStatus.idle ||
          lyrics.value.trackKey != null) {
        lyrics.value = const LyricsViewState();
      }
      return;
    }

    final key = _lyricsTrackKey(track);
    if (!forceRefresh && !ignoreSameKey && _activeLyricsKey == key) {
      return;
    }
    _activeLyricsKey = key;
    final gen = ++_lyricsRequestGen;

    if (demo) {
      lyrics.value = LyricsViewState(
        trackKey: key,
        status: LyricsLoadStatus.loaded,
        lyrics: demoTrackLyrics(title: track.title, artist: track.artist),
      );
      return;
    }

    lyrics.value = LyricsViewState(
      trackKey: key,
      status: LyricsLoadStatus.loading,
    );

    final duration = track.duration > Duration.zero
        ? track.duration
        : _state.duration;
    unawaited(
      _fetchLyricsFor(
        gen: gen,
        key: key,
        track: track,
        duration: duration,
        forceRefresh: forceRefresh,
      ),
    );
  }

  Future<void> _fetchLyricsFor({
    required int gen,
    required String key,
    required ShellTrack track,
    required Duration duration,
    required bool forceRefresh,
  }) async {
    final resolver = _lyricsResolver;
    bool isCancelled() => _disposed || gen != _lyricsRequestGen;

    final LyricsLookupResult result;
    if (resolver != null) {
      result = await resolver.resolveLyrics(
        title: track.title,
        artist: track.artist,
        album: track.album,
        duration: duration,
        localPath: track.localPath,
        forceRefresh: forceRefresh,
        isCancelled: isCancelled,
      );
    } else if (track.localPath case final localPath?) {
      final sidecar = await readSidecarLyrics(localPath);
      result = sidecar != null
          ? LyricsLookupResult.found(sidecar)
          : const LyricsLookupResult.notFound();
    } else {
      result = const LyricsLookupResult.notFound();
    }

    if (isCancelled()) return;

    switch (result.status) {
      case LyricsOutcomeStatus.found:
        lyrics.value = LyricsViewState(
          trackKey: key,
          status: LyricsLoadStatus.loaded,
          lyrics: result.lyrics,
        );
      case LyricsOutcomeStatus.transientError:
        lyrics.value = LyricsViewState(
          trackKey: key,
          status: LyricsLoadStatus.error,
        );
      case LyricsOutcomeStatus.notFound:
        final disabled = resolver != null && !resolver.remoteLyricsEnabled;
        lyrics.value = LyricsViewState(
          trackKey: key,
          status: disabled
              ? LyricsLoadStatus.networkDisabled
              : LyricsLoadStatus.notFound,
        );
    }
  }

  void previous() => _run(_playback.previous(restartCurrent: true));

  void next() => _run(_playback.next());

  void setVolume(double volume) => _run(_playback.setVolume(volume));

  void setPlaybackRate(double rate) {
    if (_disposed) return;
    final normalized = normalizePlaybackRate(rate);
    if (normalized == _state.playbackRate) return;
    _run(_playback.setPlaybackRate(normalized));
  }

  void toggleShuffle() {
    final state = _playback.state;
    if (state.track != null) _playback.setShuffle(!state.shuffle);
  }

  void setShuffle(bool shuffle) => _playback.setShuffle(shuffle);

  void setRepeat(RepeatMode mode) => _playback.setRepeat(mode);

  void cycleRepeat() {
    final state = _playback.state;
    if (state.track == null) return;
    final modes = RepeatMode.values;
    _playback.setRepeat(modes[(state.repeat.index + 1) % modes.length]);
  }

  PlayableTrack _playable(ShellTrack entry) => PlayableTrack(entry._track, () {
    if (demo) return Future.value(DemoAudioEngine.pathFor(entry.duration));
    final localPath = entry._track.localPath;
    if (localPath != null) return Future.value(localPath);
    final session = _session;
    if (session == null) throw const PlaybackException('No music session.');
    return _downloadTelegramTrack(session, entry._track);
  });

  Future<String> _downloadTelegramTrack(
    MusicSession session,
    Track track,
  ) async {
    final path = await session.download(track);
    final current = _playback.state.track;
    if (!_disposed &&
        current?.identity == track.identity &&
        session.selectedChat?.id == track.chatId) {
      // The session publishes recovered tags before returning the local file.
      // Refresh the selected track without changing transport or queue order.
      for (final updated in session.tracks) {
        if (updated.messageId == track.messageId) {
          if (!identical(updated, current)) {
            _playback.refreshTrackMetadata(updated);
          }
          break;
        }
      }
    }
    return path;
  }

  // Playback commands already publish selection and transport failures.
  static void _run(Future<void> command) {
    unawaited(command.onError<PlaybackException>((_, _) {}));
  }

  Future<void> _seedDemo() async {
    final loading = _playback.setQueue(
      _tracks.take(12).map(_playable),
      index: 2,
      play: false,
    );
    await Future.wait([loading, _playback.setVolume(0.68)]);
    final state = _playback.state;
    if (!_disposed &&
        identical(state.track, _tracks[2]._track) &&
        state.status == PlaybackStatus.paused &&
        state.position == Duration.zero) {
      await _playback.seek(const Duration(seconds: 92));
    }
  }

  void _onLocalFilesDeleted(Set<String> deletedPaths) {
    if (_disposed || deletedPaths.isEmpty) return;
    _run(
      _playback.removeTracksWhere(
        (track) =>
            track.localPath != null && deletedPaths.contains(track.localPath),
      ),
    );
  }

  void _onLibraryChanged() {
    _rebuildLibrary(notify: true);
    final nextLyricsRevision = _localLibrary?.lyricsRevision ?? 0;
    if (nextLyricsRevision != _lastLyricsRevision) {
      _lastLyricsRevision = nextLyricsRevision;
      _resolveCurrentLyrics(forceRefresh: false, ignoreSameKey: true);
    }
  }

  void _rebuildLibrary({required bool notify}) {
    if (demo) {
      _refreshVisible();
      return;
    }
    final local = _localLibrary;
    if (local != null &&
        _ambientArtworkOverride == null &&
        ambientArtwork.value != local.ambientArtworkPrefs) {
      ambientArtwork.value = local.ambientArtworkPrefs;
    }
    if (local != null &&
        _accentOverride == null &&
        accent.value != local.accentPrefs) {
      accent.value = local.accentPrefs;
    }
    if (local != null &&
        _crossfadeOverride == null &&
        crossfade.value != local.crossfadePrefs) {
      crossfade.value = local.crossfadePrefs;
      _playback.setCrossfade(crossfade.value.duration);
    }
    if (local != null && playbackRate != local.playbackRate) {
      _run(_playback.setPlaybackRate(local.playbackRate));
    }
    if (local != null && uiScale.value != local.uiScale) {
      uiScale.value = normalizeUiScale(local.uiScale);
    }
    if (local != null &&
        _equalizerOverride == null &&
        _eqSaveTimer == null &&
        equalizer.value != local.equalizerPrefs) {
      equalizer.value = local.equalizerPrefs;
      _playback.setEqualizer(equalizer.value);
    }
    if (local != null &&
        _networkProxyOverride == null &&
        networkProxy.value != local.networkProxyPrefs) {
      networkProxy.value = local.networkProxyPrefs;
      _onNetworkProxyChanged?.call(networkProxy.value);
    }
    final session = _session;
    final ready = session != null && session.stage == SessionStage.ready;
    final sessionReset = !ready && _sessionReady;
    _sessionReady = ready;

    final nextFolders = local?.folders ?? const <LocalFolder>[];
    final nextLocalCatalog = local?.tracks ?? const <Track>[];
    final nextLocalFavorites = local?.favoritePaths ?? const <String>{};
    final nextPlaylists = local?.userPlaylists ?? const <UserPlaylist>[];
    final nextDuplicates =
        local?.pendingDuplicateGroups ?? const <DuplicateGroup>[];
    final nextSource = ready ? session.selectedChat : null;
    final nextTelegramCatalog = ready ? session.tracks : const <Track>[];

    final sourceChanged =
        nextSource?.id != _source?.id ||
        nextSource?.title != _source?.title ||
        nextSource?.isSavedMessages != _source?.isSavedMessages;

    final foldersChanged = !_sameFolders(_localFolders, nextFolders);
    final localTracksChanged = !identical(nextLocalCatalog, _localCatalog);
    final favoritesChanged = !setEquals(
      nextLocalFavorites,
      _localFavoritePaths,
    );
    final playlistsChanged = !identical(nextPlaylists, _localPlaylists);
    final duplicatesChanged = !identical(nextDuplicates, _localDuplicateGroups);
    final telegramTracksChanged = !identical(
      nextTelegramCatalog,
      _telegramCatalog,
    );

    if (!sessionReset &&
        !sourceChanged &&
        !foldersChanged &&
        !localTracksChanged &&
        !playlistsChanged &&
        !duplicatesChanged &&
        !telegramTracksChanged) {
      if (favoritesChanged) {
        _localFavoritePaths = nextLocalFavorites;
        if (_section == LibrarySection.favorites) _refreshVisible();
        if (notify) notifyListeners();
      }
      return;
    }

    if (sessionReset) {
      _favorites.removeWhere((_, track) => !track._track.isLocal);
      _run(_playback.removeTracksWhere((track) => !track.isLocal));
    }

    _localFolders = nextFolders;
    _localCatalog = nextLocalCatalog;
    _localFavoritePaths = nextLocalFavorites;
    if (localTracksChanged) {
      _localTrackPaths = {
        for (final track in nextLocalCatalog)
          if (track.localPath != null) track.localPath!,
      };
    }
    _localPlaylists = nextPlaylists;
    _localDuplicateGroups = nextDuplicates;
    _source = nextSource;
    _telegramCatalog = nextTelegramCatalog;

    _sourceTitles.clear();
    final nextSources = <String>[];
    for (final folder in _localFolders) {
      nextSources.add(folder.sourceKey);
      _sourceTitles[folder.sourceKey] = folder.label;
    }
    if (nextSource != null) {
      final chatKey = nextSource.id.toString();
      nextSources.add(chatKey);
      _sourceTitles[chatKey] = nextSource.title;
    }
    _sources = List.unmodifiable(nextSources);

    if (_section == LibrarySection.source &&
        _sectionValue != null &&
        !_sources.contains(_sectionValue)) {
      _section = LibrarySection.library;
      _sectionValue = null;
    }

    _tracks = [
      for (final track in _localCatalog) _project(track),
      for (final track in _telegramCatalog) _project(track),
    ];
    _indexGroupTitles();
    _groupTracks.clear();
    _refreshVisible();
    if (sessionReset) _readPlayback(_playback.state);
    if (notify) notifyListeners();
  }

  void _indexGroupTitles() {
    _albumTitles.clear();
    _artistTitles.clear();
    for (final track in _tracks) {
      if (track.album.isNotEmpty) {
        _albumTitles[track.albumKey] = preferredArtistLabel(
          _albumTitles[track.albumKey] ?? '',
          track.album,
        );
      }
      for (final name in track.artists) {
        final key = normalizeArtistKey(name);
        _artistTitles[key] = preferredArtistLabel(
          _artistTitles[key] ?? '',
          name,
        );
      }
    }
  }

  static bool _sameFolders(List<LocalFolder> a, List<LocalFolder> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].path != b[i].path || a[i].label != b[i].label) return false;
    }
    return true;
  }

  ShellTrack _project(Track track) {
    if (demo) return _tracks[track.messageId - 1];
    final sourceKey = track.sourceKey ?? track.chatId.toString();
    return ShellTrack._(
      track,
      album: track.album,
      source: sourceKey,
      sourceTitle: _sourceTitles[sourceKey],
    );
  }

  void _savePlaybackModes() {
    final current = _playback.state;
    _localLibrary?.setPlaybackModes(
      shuffle: current.shuffle,
      repeat: current.repeat,
    );
  }

  void _readPlayback(PlaybackSnapshot state, {bool initial = false}) {
    if (!initial &&
        _session != null &&
        !_sessionReady &&
        !identical(state, _playback.state)) {
      return;
    }
    final before = _state;
    _state = state;
    if (before.shuffle != state.shuffle || before.repeat != state.repeat) {
      _savePlaybackModes();
    }
    if (before.playbackRate != state.playbackRate) {
      final local = _localLibrary;
      if (local != null && local.playbackRate != state.playbackRate) {
        unawaited(local.setPlaybackRate(state.playbackRate));
      }
    }
    final track = state.track;
    final trackChanged = !identical(track, _current?._track);
    final revealMiniPlayer =
        _miniPlayerDismissed &&
        identical(state, _playback.state) &&
        (track?.identity != _current?.id ||
            (state.isLoading && !before.isLoading) ||
            (state.status == PlaybackStatus.playing &&
                before.status != PlaybackStatus.playing));
    if (revealMiniPlayer) _miniPlayerDismissed = false;
    if (trackChanged) {
      _current = track == null ? null : _project(track);
      _selectedId = _current?.id;
      _resolveCurrentLyrics();
    }
    final wasEndOfTrack = sleepTimerEndOfTrack.value;
    sleepTimerEndOfTrack.value = state.stopAfterCurrentTrack;
    if (!initial && wasEndOfTrack != sleepTimerEndOfTrack.value) {
      _syncSleepTimerNotification();
    }
    if (track != null &&
        track.localPath != null &&
        track.duration <= Duration.zero &&
        state.duration > Duration.zero) {
      _localLibrary?.updateDurationIfUnknown(track.localPath!, state.duration);
    }
    final queueChanged = initial || !identical(before.upcoming, state.upcoming);
    if (queueChanged) {
      _upcoming = List.unmodifiable(state.upcoming.map(_project));
    }
    position.value = state.position;
    if (revealMiniPlayer ||
        trackChanged ||
        queueChanged ||
        before.status != state.status ||
        before.duration != state.duration ||
        before.volume != state.volume ||
        before.playbackRate != state.playbackRate ||
        before.shuffle != state.shuffle ||
        before.repeat != state.repeat ||
        before.canSeek != state.canSeek ||
        before.canNext != state.canNext ||
        before.canPrevious != state.canPrevious ||
        before.stopAfterCurrentTrack != state.stopAfterCurrentTrack ||
        before.isLoading != state.isLoading ||
        before.error != state.error) {
      notifyListeners();
    }
  }

  void _refreshVisible() {
    final value = _sectionValue;
    if (value != null &&
        (_section == LibrarySection.album ||
            _section == LibrarySection.artist)) {
      _visible = tracksInGroup(_section, value);
      return;
    }
    final filtered = switch (_section) {
      LibrarySection.library => _matchingTracks(_query),
      LibrarySection.favorites => [
        ..._favorites.values,
        if (_localLibrary case final local?)
          for (final path in _localFavoritePaths)
            if (local.trackForPath(path) case final track?) _project(track),
      ],
      LibrarySection.source => _tracks.where((track) => track.source == value),
      LibrarySection.playlist =>
        value == null ? const <ShellTrack>[] : playlistTracks(value),
      LibrarySection.album ||
      LibrarySection.artist ||
      LibrarySection.search ||
      LibrarySection.settings => const <ShellTrack>[],
    };
    _visible = List.unmodifiable(filtered);
  }

  Iterable<ShellTrack> _matchingTracks(String query) {
    final normalized = query.trim().toLowerCase();
    if (normalized.isEmpty) return _tracks;
    final terms = normalized.split(_wordSeparator);
    return _tracks.where((track) {
      final search =
          '${track.title} ${track.artist} ${track.albumArtist} ${track.album}'
              .toLowerCase();
      return terms.every(search.contains);
    });
  }

  @override
  void dispose() {
    _disposed = true;
    // The final media command may still be queued on the snapshot stream.
    _savePlaybackModes();
    if (_eqSaveTimer != null) {
      _eqSaveTimer!.cancel();
      _eqSaveTimer = null;
      if (_equalizerOverride == null) {
        unawaited(_localLibrary?.setEqualizerPrefs(equalizer.value));
      }
    }
    _localLibrary?.removeListener(_onLibraryChanged);
    _localLibrary?.removeFilesDeletedListener(_onLocalFilesDeleted);
    _lyricsResolver?.removeListener(_onLyricsConfigChanged);
    _session?.removeListener(_onLibraryChanged);
    _playbackChanges.cancel().ignore();
    _sleepTimerNotifier?.setHandlers();
    unawaited(_sleepTimerNotifier?.cancel());
    _sleepTimer?.cancel();
    sleepTimerRemaining.dispose();
    sleepTimerEndOfTrack.dispose();
    position.dispose();
    localeOverride.dispose();
    uiScale.dispose();
    ambientArtwork.dispose();
    accent.dispose();
    crossfade.dispose();
    equalizer.dispose();
    networkProxy.dispose();
    lyrics.dispose();
    super.dispose();
  }
}

const _demoSources = ['savedMessages', 'musicCabinet', 'quietRadio'];
final _wordSeparator = RegExp(r'\s+');

typedef _Fixture = (String, String, String, int, int?);
const _front = <_Fixture>[
  ('Midnight Signals', 'Neon Coast', 'City Frequencies', 243, 0),
  ('Blue Hours', 'The Northbound', 'Late Transit', 187, 1),
  ('Low Tide', 'Harbor Lines', 'A Quiet Shore', 212, 2),
  ('A Walk Through Pines', 'Soft Current', 'Earth Tones', 316, 3),
  ('Night Ferry', 'Neon Coast', 'City Frequencies', 258, 4),
  ('Afterglow', 'Soft Current', 'Earth Tones', 283, 5),
  ('End of the Line', 'The Northbound', 'Late Transit', 225, 6),
  ('Последний свет над заливом', 'Harbor Lines', 'A Quiet Shore', 267, 7),
  ('Rooms Without Windows', 'Field Notes', 'Rooms Without Windows', 323, null),
  ('Cold Glass', 'Paper Satellites', 'Quiet Machines', 204, 1),
  (
    'The Light That Stayed On Until the Very Last Train',
    'Field Notes',
    'Rooms Without Windows',
    362,
    4,
  ),
  ('Low Tide', 'Harbor Lines', 'A Quiet Shore', 212, 2),
];

List<ShellTrack> _demoTracks() {
  const phrases = [
    'Satellite',
    'Embers',
    'Stillwater',
    'Daybreak',
    'North of Nowhere',
    'A Day Elsewhere',
    'Surface Noise',
    'Nocturne',
    'First Snow',
  ];
  return List.generate(192, (index) {
    final (title, artist, album, seconds, artwork) =
        _front[index % _front.length];
    final source = index % _demoSources.length;
    return ShellTrack._(
      Track(
        chatId: -source - 1,
        messageId: index + 1,
        title: index < _front.length
            ? title
            : '${phrases[(index ~/ 4) % phrases.length]} · ${index - _front.length + 1}',
        artist: artist,
        duration: Duration(
          seconds: seconds + (index < _front.length ? 0 : index % 40),
        ),
      ),
      album: album,
      source: _demoSources[source],
      artwork: artwork,
    );
  }, growable: false);
}
