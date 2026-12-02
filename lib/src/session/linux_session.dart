import 'dart:async';
import 'dart:collection';

import '../catalog.dart';
import '../library.dart';
import '../local/audio_metadata.dart';
import '../platform/profile.dart';
import '../telegram/telegram.dart';
import 'session.dart';

final class LinuxMusicSession extends MusicSession {
  LinuxMusicSession()
    : _openProfile = Profile.open,
      _openTelegram = _createTelegram;

  /// Uses the same catalog and orchestration with a supplied profile and wire.
  LinuxMusicSession.withInfrastructure({
    required Future<Profile> Function() openProfile,
    required Future<TelegramClient> Function(Profile, TelegramCredentials)
    openTelegram,
  }) : _openProfile = openProfile,
       _openTelegram = openTelegram;

  final Future<Profile> Function() _openProfile;
  final Future<TelegramClient> Function(Profile, TelegramCredentials)
  _openTelegram;
  final _trackAccounts = Expando<int>();
  _Run? _run;
  _Sync? _index;
  Future<void>? _closing;
  Future<void>? _signingOut;
  bool _closed = false;
  ({Profile? profile, SessionProblem problem})? _blocked;

  SessionStage _stage = SessionStage.disconnected;
  SessionProblem? _problem;
  AuthPrompt? _prompt;
  int? _errorCode;
  SourceChat? _selectedChat;
  List<Track> _tracks = [];
  List<Track> _trackView = const [];
  bool _syncFailed = false;

  @override
  SessionStage get stage => _stage;
  @override
  AuthPrompt? get prompt => _prompt;
  @override
  SessionProblem? get problem => _problem;
  @override
  int? get errorCode => _prompt?.errorCode ?? _errorCode;
  @override
  SourceChat? get selectedChat => _selectedChat;
  @override
  List<Track> get tracks => _trackView;
  @override
  bool get syncing => _index != null;
  @override
  bool get syncFailed => _syncFailed;

  @override
  Future<void> start({bool replaceCredentials = false}) {
    if (_closed) return Future.value();
    if (_signingOut case final signingOut?) return signingOut;
    final previous = _run;
    if (previous != null &&
        !replaceCredentials &&
        _stage != SessionStage.failed) {
      return previous.started;
    }

    final run = _run = _Run();
    final stopped = previous == null ? null : _stop(previous);
    run.started = Future.microtask(
      () => _initialize(run, stopped, replaceCredentials),
    );
    _reset(SessionStage.starting);
    notifyListeners();
    return run.started;
  }

  void _reset(SessionStage stage) {
    _cancelIndex();
    _stage = stage;
    _problem = null;
    _prompt = null;
    _errorCode = null;
    _selectedChat = null;
    _tracks = [];
    _trackView = const [];
    _syncFailed = false;
  }

  @override
  Future<void> signOut() {
    if (_signingOut case final signingOut?) return signingOut;
    if (_closed || _stage != SessionStage.ready) return Future.value();
    final run = _run!;
    final signingOut = _signingOut = Future.microtask(() => _signOut(run));
    _reset(SessionStage.signingOut);
    notifyListeners();
    return signingOut;
  }

  Future<void> _signOut(_Run run) async {
    try {
      try {
        await run.telegram!.signOut();
      } finally {
        await _release(run);
      }
      if (!_isCurrent(run)) return;
      _run = null;
      _stage = SessionStage.disconnected;
    } catch (error) {
      if (!_isCurrent(run)) return;
      _stage = SessionStage.failed;
      _problem = SessionProblem.signOut;
      _errorCode = error is TelegramFailure ? error.code : null;
    } finally {
      _signingOut = null;
      if (!_closed) notifyListeners();
    }
  }

  Future<void> _initialize(
    _Run run,
    Future<void>? previousStopped,
    bool replaceCredentials,
  ) async {
    var problem = SessionProblem.profile;
    try {
      // Do not reopen a profile while its old client is still using it.
      await previousStopped?.catchError((Object _) {});
      _requireCurrent(run);
      if (_blocked != null) throw const _SessionUnavailable();
      final profile = await _acquireProfile(run);
      _requireCurrent(run);
      final credentials = await profile.credentials(
        (prompt) async {
          final action = await _readAction(
            run,
            SessionStage.credentials,
            prompt,
          );
          if (action is SubmitAuthValue) return action.value;
          throw const _SessionUnavailable();
        },
        replace: replaceCredentials,
        cancelled: run.cancelled.future,
      );
      _requireCurrent(run);
      problem = SessionProblem.telegram;
      final telegram = run.telegram = await _openTelegram(profile, credentials);
      _requireCurrent(run);
      problem = SessionProblem.authorization;
      _stage = SessionStage.authorizing;
      notifyListeners();
      _requireCurrent(run);
      await telegram.authorize(
        (prompt) => _readAction(run, SessionStage.authorizing, prompt),
      );
      _requireCurrent(run);
      final account = run.account = await telegram.accountId();
      _requireCurrent(run);
      problem = SessionProblem.catalog;
      final catalog = run.catalog = Catalog.open(profile.catalogPath);
      final chat = catalog.selectedChat(account);
      if (chat != null) {
        _installTracks(account, catalog.tracks(account, chat.id));
      }
      _selectedChat = chat;
      _stage = SessionStage.ready;
      if (chat == null) {
        notifyListeners();
      } else {
        // Restored tracks are visible on the first ready notification. Waiting
        // for remote history is never part of becoming ready.
        unawaited(sync());
      }
    } catch (error) {
      if (!_isCurrent(run)) return;
      final native = error is TelegramFailure ? error : null;
      _stage = SessionStage.failed;
      _problem =
          _blocked?.problem ??
          switch (native?.kind) {
            TelegramFailureKind.credentials => SessionProblem.credentials,
            TelegramFailureKind.unsupportedAuthorization =>
              SessionProblem.authorizationUnsupported,
            _ => problem,
          };
      _prompt = null;
      _errorCode = native?.code;
      notifyListeners();
      await _release(run).catchError((Object _) {});
    }
  }

  Future<Profile> _acquireProfile(_Run run) {
    var abandoned = false;
    final opening = _openProfile().then((profile) {
      if (abandoned) {
        profile.close().ignore();
        throw const _SessionUnavailable();
      }
      run.profile = profile;
      return profile;
    });
    return Future.any([
      opening,
      run.cancelled.future.then<Profile>(
        (_) => throw const _SessionUnavailable(),
      ),
    ]).timeout(const Duration(seconds: 25)).whenComplete(() {
      abandoned = true;
    });
  }

  Future<AuthAction> _readAction(
    _Run run,
    SessionStage stage,
    AuthPrompt prompt,
  ) {
    _requireCurrent(run);
    final pending = run.pendingInput = Completer<AuthAction>();
    _stage = stage;
    _prompt = prompt;
    notifyListeners();
    return pending.future;
  }

  @override
  void submit(String value) => _respond(SubmitAuthValue(value));

  @override
  void resendCode() {
    if (_prompt?.canResend == true) _respond(const ResendAuthCode());
  }

  @override
  void changePhoneNumber() {
    if (_prompt?.canChangePhoneNumber == true) {
      _respond(const ChangeAuthPhoneNumber());
    }
  }

  void _respond(AuthAction action) {
    final run = _run;
    final pending = run?.pendingInput;
    if (_closed || run == null || pending == null) return;
    run.pendingInput = null;
    _prompt = null;
    pending.complete(action);
    notifyListeners();
  }

  @override
  Future<List<SourceChat>> chats(String query) async {
    final run = _readyRun();
    final rows = await run.telegram!.chats(query: query);
    _requireReady(run);
    return rows;
  }

  @override
  Future<void> selectChat(SourceChat chat) async {
    final run = _readyRun();
    final account = run.account!;
    final catalog = run.catalog!;
    final List<Track> cached;
    try {
      cached = catalog.tracks(account, chat.id);
      catalog.selectChat(account, chat);
    } catch (_) {
      throw StateError('Could not select the Telegram source.');
    }
    _cancelIndex();
    _selectedChat = chat;
    _installTracks(account, cached);
    unawaited(sync());
  }

  @override
  Future<void> sync() {
    final run = _run;
    final chat = _selectedChat;
    if (_closed ||
        run == null ||
        _stage != SessionStage.ready ||
        chat == null) {
      return Future.value();
    }
    final current = _index;
    if (current != null) return current.done.future;
    final index = _index = _Sync();
    final account = run.account!;
    final catalog = run.catalog!;
    _syncFailed = false;
    index.subscription = run.telegram!
        .index(chat.id)
        .listen(
          (page) {
            if (!identical(_index, index) || !_isCurrent(run) || page.isEmpty) {
              return;
            }
            try {
              catalog.savePage(account, page);
              if (_mergePage(account, page)) notifyListeners();
            } catch (_) {
              _finishIndex(index, failed: true);
            }
          },
          onError: (Object _) => _finishIndex(index, failed: true),
          onDone: () => _finishIndex(index, failed: false),
          cancelOnError: true,
        );
    notifyListeners();
    return index.done.future;
  }

  void _finishIndex(_Sync index, {required bool failed}) {
    if (!identical(_index, index)) return;
    _cancelIndex();
    _syncFailed = failed;
    if (!_closed) notifyListeners();
  }

  void _cancelIndex() {
    final index = _index;
    if (index == null) return;
    _index = null;
    // An async* page can already be waiting for TDLib. Its eventual completion
    // cannot persist rows or send notifications after this source is replaced.
    index.subscription.cancel().ignore();
    index.done.complete();
  }

  void _installTracks(int account, List<Track> tracks) {
    for (final track in tracks) {
      _trackAccounts[track] = account;
    }
    _tracks = tracks;
    _trackView = UnmodifiableListView(_tracks);
  }

  // Both inputs are newest first. Only the range covered by this page needs
  // merging; do not query or copy every other track for each new page.
  bool _mergePage(int account, List<Track> page) {
    final start = _trackIndex(page.first.messageId);
    final oldest = page.last.messageId;
    var end = _trackIndex(oldest);
    if (end < _tracks.length && _tracks[end].messageId == oldest) end++;
    if (start == end) {
      for (final track in page) {
        _trackAccounts[track] = account;
      }
      _tracks.insertAll(start, page);
    } else {
      var old = start;
      var changed = false;
      final merged = <Track>[];
      for (var track in page) {
        while (old < end && _tracks[old].messageId > track.messageId) {
          merged.add(_tracks[old++]);
        }
        if (old < end && _tracks[old].messageId == track.messageId) {
          final previous = _tracks[old++];
          if (track.artist.isEmpty && previous.artist.isNotEmpty ||
              track.album.isEmpty && previous.album.isNotEmpty ||
              track.duration <= Duration.zero &&
                  previous.duration > Duration.zero) {
            track = Track(
              chatId: track.chatId,
              messageId: track.messageId,
              title: track.title,
              artist: track.artist.isEmpty ? previous.artist : track.artist,
              album: track.album.isEmpty ? previous.album : track.album,
              duration: track.duration > Duration.zero
                  ? track.duration
                  : previous.duration,
            );
          }
          if (previous.title == track.title &&
              previous.artist == track.artist &&
              previous.duration == track.duration &&
              previous.album == track.album) {
            merged.add(previous);
            continue;
          }
        }
        changed = true;
        _trackAccounts[track] = account;
        merged.add(track);
      }
      if (!changed) return false;
      _tracks.replaceRange(start, end, merged);
    }
    // Publish a new read-only view as a change signal without recopying the
    // catalog. Older views of the same source share this backing list.
    _trackView = UnmodifiableListView(_tracks);
    return true;
  }

  int _trackIndex(int messageId) {
    var low = 0;
    var high = _tracks.length;
    while (low < high) {
      final middle = low + ((high - low) >> 1);
      if (_tracks[middle].messageId > messageId) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }

  @override
  Future<String> download(Track track) async {
    final run = _readyRun();
    if (_trackAccounts[track] != run.account) throw const _SessionUnavailable();
    final path = await run.telegram!.download(track);
    _requireReady(run);
    if (track.artist.isEmpty ||
        track.album.isEmpty ||
        track.duration <= Duration.zero) {
      final metadata = await readAudioMetadata(path, filenameFallback: false);
      _requireReady(run);
      // Sync may have delivered edited server metadata while the file read was
      // in flight. Fill gaps on the current catalog value, not that stale row.
      final index = _trackIndex(track.messageId);
      final current =
          _selectedChat?.id == track.chatId &&
              index < _tracks.length &&
              _tracks[index].messageId == track.messageId
          ? _tracks[index]
          : track;
      final updated = Track(
        chatId: track.chatId,
        messageId: track.messageId,
        title: current.title,
        artist: current.artist.isEmpty ? metadata.artist : current.artist,
        album: current.album.isEmpty ? metadata.album : current.album,
        duration: current.duration > Duration.zero
            ? current.duration
            : metadata.duration,
      );
      if (updated.artist != current.artist ||
          updated.album != current.album ||
          updated.duration != current.duration) {
        run.catalog!.savePage(run.account!, [updated]);
        if (_selectedChat?.id == track.chatId &&
            _mergePage(run.account!, [updated])) {
          notifyListeners();
        }
      }
    }
    return path;
  }

  _Run _readyRun() {
    final run = _run;
    if (_closed || run == null || _stage != SessionStage.ready) {
      throw const _SessionUnavailable();
    }
    return run;
  }

  void _requireReady(_Run run) {
    if (!_isCurrent(run) || _stage != SessionStage.ready) {
      throw const _SessionUnavailable();
    }
  }

  bool _isCurrent(_Run run) => !_closed && identical(_run, run);

  void _requireCurrent(_Run run) {
    if (!_isCurrent(run)) throw const _SessionUnavailable();
  }

  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    _cancelIndex();
    _prompt = null;
    try {
      await _signingOut;
      final run = _run;
      _run = null;
      if (run != null) await _stop(run);
      if (_blocked != null) throw const _SessionUnavailable();
    } finally {
      // Close can be called from a listener; don't dispose during notification.
      await Future<void>.value();
      super.dispose();
    }
  }

  Future<void> _stop(_Run run) async {
    run.cancelled.complete();
    run.pendingInput?.completeError(const _SessionUnavailable());
    run.pendingInput = null;
    // Starts cancellation of auth/download requests immediately. If the client
    // is still opening, initialization exits before touching its database.
    run.telegram?.close().ignore();
    await run.started;
    await _release(run);
  }

  Future<void> _release(_Run run) => run.releasing ??= _releaseResources(run);

  Future<void> _releaseResources(_Run run) async {
    try {
      run.catalog?.close();
    } finally {
      try {
        await run.telegram?.close();
      } catch (_) {
        // An unconfirmed native close must not allow re-opening the database,
        // even in another process. The lock is released by process exit.
        _blocked = (profile: run.profile, problem: SessionProblem.telegram);
        rethrow;
      }
      try {
        await run.profile?.close().timeout(const Duration(seconds: 3));
      } catch (_) {
        _blocked = (profile: run.profile, problem: SessionProblem.profile);
        throw const _SessionUnavailable();
      }
    }
  }

  static Future<TelegramClient> _createTelegram(
    Profile profile,
    TelegramCredentials credentials,
  ) => TelegramClient.open(
    databaseDirectory: profile.databaseDirectory,
    filesDirectory: profile.filesDirectory,
    apiId: credentials.apiId,
    apiHash: credentials.apiHash,
    databaseKey: credentials.databaseKey,
  );
}

final class _Run {
  final cancelled = Completer<void>();
  Completer<AuthAction>? pendingInput;
  late final Future<void> started;
  Future<void>? releasing;
  Profile? profile;
  TelegramClient? telegram;
  int? account;
  Catalog? catalog;
}

final class _Sync {
  final done = Completer<void>();
  late final StreamSubscription<List<Track>> subscription;
}

final class _SessionUnavailable implements Exception {
  const _SessionUnavailable();
}
