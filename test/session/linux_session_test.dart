import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/catalog.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/platform/profile.dart';
import 'package:sone/src/session/linux_session.dart';
import 'package:sone/src/session/session.dart';
import 'package:sone/src/telegram/telegram.dart';
import 'package:tdlib/td_runtime.dart' as td;

void main() {
  late Directory directory;
  late String catalogPath;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('sone-session-test-');
    catalogPath = '${directory.path}/catalog.sqlite';
    addTearDown(() => directory.delete(recursive: true));
  });

  test(
    'restores the cache, merges incremental pages and retries after failure',
    () async {
      final disk = Catalog.open(catalogPath);
      disk.selectChat(1, _firstChat);
      disk.savePage(1, [
        _track(_firstChat.id, 120),
        _track(_firstChat.id, 90),
        _track(_firstChat.id, 40),
      ]);
      disk.savePage(2, [_track(_firstChat.id, 120, 'different account')]);
      disk.close();
      final pending = Completer<td.FoundChatMessages>();
      final requested = Completer<void>();
      var retry = false;
      final wire = _Wire(
        1,
        request: (request) {
          final search = request as td.SearchChatMessages;
          expect(search.chatId, _firstChat.id);
          if (retry) return _page(search.chatId, [80]);
          if (search.fromMessageId == 0) {
            return _page(
              search.chatId,
              [140, 120, 100],
              next: 100,
              title: 'fresh',
            );
          }
          requested.complete();
          return pending.future;
        },
      );
      final profile = _Profile(catalogPath);
      final session = _session([profile], [wire]);
      addTearDown(session.close);
      List<int>? firstReady;
      session.addListener(() {
        if (session.stage == SessionStage.ready) {
          firstReady ??= _ids(session);
        }
      });

      await session.start();
      expect(firstReady, [120, 90, 40]);
      expect(session.selectedChat?.id, _firstChat.id);
      final indexing = session.sync();
      await requested.future;
      expect(session.syncing, isTrue);
      expect(_ids(session), [140, 120, 100, 90, 40]);
      expect(session.tracks[1].title, 'fresh 120');
      expect(() => session.tracks.clear(), throwsUnsupportedError);
      final saved = Catalog.open(catalogPath);
      expect(saved.tracks(1, _firstChat.id).map((track) => track.messageId), [
        140,
        120,
        100,
        90,
        40,
      ]);
      expect(saved.tracks(2, _firstChat.id).single.title, 'different account');
      saved.close();

      pending.completeError(TimeoutException('fixture network detail'));
      await indexing;
      expect(session.syncing, isFalse);
      expect(session.syncFailed, isTrue);
      expect(_ids(session), [140, 120, 100, 90, 40]);

      retry = true;
      await session.sync();
      expect(session.syncFailed, isFalse);
      expect(_ids(session), [140, 120, 100, 90, 80, 40]);
    },
  );

  test(
    'source selection returns while syncing and discards late pages',
    () async {
      final disk = Catalog.open(catalogPath);
      disk.selectChat(1, _firstChat);
      disk.savePage(1, [_track(_firstChat.id, 60), _track(_secondChat.id, 60)]);
      disk.close();
      final firstPage = Completer<td.FoundChatMessages>();
      final secondPage = Completer<td.FoundChatMessages>();
      final firstRequested = Completer<void>();
      final secondRequested = Completer<void>();
      final wire = _Wire(
        1,
        request: (request) {
          final search = request as td.SearchChatMessages;
          if (search.chatId == _firstChat.id) {
            firstRequested.complete();
            return firstPage.future;
          }
          expect(search.chatId, _secondChat.id);
          secondRequested.complete();
          return secondPage.future;
        },
      );
      final session = _session([_Profile(catalogPath)], [wire]);
      addTearDown(session.close);

      await session.start();
      await firstRequested.future;
      final oldIndex = session.sync();
      await session.selectChat(_secondChat);
      await oldIndex;
      await secondRequested.future;
      expect(session.selectedChat?.id, _secondChat.id);
      expect(session.syncing, isTrue);
      expect(session.tracks.single.chatId, _secondChat.id);

      final currentIndex = session.sync();
      firstPage.complete(_page(_firstChat.id, [100]));
      secondPage.complete(_page(_secondChat.id, [110]));
      await currentIndex;
      expect(_ids(session), [110, 60]);
      expect(session.syncFailed, isFalse);
      final saved = Catalog.open(catalogPath);
      expect(saved.selectedChat(1)?.id, _secondChat.id);
      expect(saved.tracks(1, _firstChat.id).single.messageId, 60);
      expect(saved.tracks(1, _secondChat.id).first.messageId, 110);
      saved.close();
    },
  );

  test(
    'sign-out waits for native close and isolates the next account',
    () async {
      final disk = Catalog.open(catalogPath);
      disk.selectChat(1, _firstChat);
      disk.savePage(1, [_track(_firstChat.id, 1, 'account one')]);
      disk.selectChat(2, _firstChat);
      disk.savePage(2, [_track(_firstChat.id, 1, 'account two')]);
      disk.close();
      final search = Completer<td.Chats>();
      final searchRequested = Completer<void>();
      final logoutRequested = Completer<void>();
      final first = _Profile(catalogPath);
      final second = _Profile(catalogPath);
      final oldWire = _Wire(
        1,
        request: (request) {
          switch (request) {
            case td.SearchChatMessages():
              return _page(request.chatId, []);
            case td.CreatePrivateChat():
              return td.Chat.fromJson({
                'id': 1,
                'type': {'@type': 'chatTypePrivate', 'user_id': 1},
                'permissions': <String, dynamic>{},
                'notification_settings': <String, dynamic>{},
                'available_reactions': {'@type': 'chatAvailableReactionsAll'},
                'video_chat': <String, dynamic>{},
              });
            case td.SearchChatsOnServer():
              searchRequested.complete();
              return search.future;
            case td.LogOut():
              logoutRequested.complete();
              return const td.Ok();
            default:
              fail(
                'Unexpected old-account request ${request.getConstructor()}',
              );
          }
        },
      );
      final newWire = _Wire(
        2,
        request: (request) {
          final index = request as td.SearchChatMessages;
          return _page(index.chatId, []);
        },
      );
      final session = _session([first, second], [oldWire, newWire]);
      addTearDown(session.close);
      await session.start();
      final oldTrack = session.tracks.single;
      final oldSearch = expectLater(
        session.chats('old'),
        throwsA(isA<Exception>()),
      );
      await searchRequested.future;

      final signingOut = session.signOut();
      await logoutRequested.future;
      expect(session.stage, SessionStage.signingOut);
      expect(session.selectedChat, isNull);
      expect(session.tracks, isEmpty);
      search.complete(const td.Chats(totalCount: 0, chatIds: []));
      await oldSearch;
      expect(first.closeCount, 0);

      oldWire._states.add(const td.AuthorizationStateClosed());
      await signingOut;
      expect(session.stage, SessionStage.disconnected);
      expect(session.tracks, isEmpty);
      expect(first.closeCount, 1);
      expect(oldWire.closeCount, 1);
      await session.start();
      expect(second.replacements, [false]);
      expect(session.tracks.single.title, 'account two');
      await expectLater(session.download(oldTrack), throwsA(isA<Exception>()));
    },
  );

  test('failed sign-out does not claim the account is disconnected', () async {
    final wire = _Wire(
      1,
      request: (request) {
        expect(request, isA<td.LogOut>());
        throw td.TdException(
          const td.TdError(code: 500, message: 'fixture logout failure'),
          request,
        );
      },
    );
    final session = _session([_Profile(catalogPath)], [wire]);
    addTearDown(session.close);
    await session.start();
    await session.signOut();
    expect(session.stage, SessionStage.failed);
    expect(session.problem, SessionProblem.signOut);
    expect(session.errorCode, 500);
  });

  test(
    'changing API data interrupts a pending login and prompts again',
    () async {
      final oldProfile = _Profile(catalogPath);
      final newProfile = _Profile(catalogPath, prompt: true);
      final oldClient = _Wire(
        1,
        initial: const td.AuthorizationStateWaitPhoneNumber(),
        request: (request) =>
            fail('Unexpected request ${request.getConstructor()}'),
      );
      final newClient = _Wire(
        2,
        request: (request) =>
            fail('Unexpected request ${request.getConstructor()}'),
      );
      final session = _session(
        [oldProfile, newProfile],
        [oldClient, newClient],
      );
      addTearDown(session.close);
      final phone = Completer<void>();
      final newInputs = <AuthInput>[];
      session.addListener(() {
        switch (session.prompt?.input) {
          case AuthInput.phone:
            phone.complete();
          case final AuthInput input
              when session.stage == SessionStage.credentials:
            newInputs.add(input);
            session.submit('fixture');
          default:
            break;
        }
      });
      final started = session.start();
      await phone.future;
      expect(oldProfile.replacements, [false]);
      await session.start(replaceCredentials: true);
      await started;
      expect(newProfile.replacements, [true]);
      expect(newInputs, [AuthInput.apiId, AuthInput.apiHash]);
      expect(oldClient.closeCount, 1);
      expect(session.stage, SessionStage.ready);
    },
  );

  test(
    'keyring and Telegram prompts are typed and cancellation settles start',
    () async {
      final profile = _Profile(catalogPath, prompt: true);
      final wire = _Wire(
        1,
        initial: const td.AuthorizationStateWaitPhoneNumber(),
        request: (request) => throw td.TdException(
          const td.TdError(code: 400, message: 'PHONE_NUMBER_INVALID'),
          request,
        ),
      );
      final session = _session([profile], [wire]);
      addTearDown(session.close);
      final observed = <AuthInput>[];
      final rejected = Completer<void>();
      session.addListener(() {
        final prompt = session.prompt;
        if (prompt == null) return;
        final input = prompt.input;
        observed.add(input);
        switch (input) {
          case AuthInput.apiId:
            expect(session.stage, SessionStage.credentials);
            session.submit('1');
          case AuthInput.apiHash:
            session.submit(_credentials.apiHash);
          case AuthInput.phone:
            expect(session.stage, SessionStage.authorizing);
            if (prompt.rejected) {
              expect(prompt.errorCode, 400);
              rejected.complete();
            } else {
              session.submit('fixture');
            }
          default:
            fail('Unexpected prompt $input');
        }
      });

      final started = session.start();
      await rejected.future;
      final closing = session.close();
      expect(identical(closing, session.close()), isTrue);
      await Future.wait([started, closing]);
      expect(observed, [
        AuthInput.apiId,
        AuthInput.apiHash,
        AuthInput.phone,
        AuthInput.phone,
      ]);
      expect(profile.closeCount, 1);
      expect(wire.closeCount, 1);
    },
  );

  test(
    'closing during profile acquisition disposes any late resource',
    () async {
      final opening = Completer<Profile>();
      final requested = Completer<void>();
      final session = LinuxMusicSession.withInfrastructure(
        openProfile: () {
          requested.complete();
          return opening.future;
        },
        openTelegram: (_, _) => fail('A closed session must not start TDLib.'),
      );
      final started = session.start();
      await requested.future;
      await Future.wait([started, session.close()]);
      final lateProfile = _Profile(catalogPath);
      opening.complete(lateProfile);
      await lateProfile.closed.future;
      expect(lateProfile.closeCount, 1);
    },
  );

  test('unconfirmed native shutdown keeps the profile reserved', () async {
    final profile = _Profile(catalogPath);
    final wire = _Wire(
      1,
      refusesClose: true,
      request: (request) =>
          fail('Unexpected request ${request.getConstructor()}'),
    );
    final session = _session([profile], [wire]);
    await session.start();
    expect(session.stage, SessionStage.ready);

    await session.start(replaceCredentials: true);
    expect(session.stage, SessionStage.failed);
    expect(session.problem, SessionProblem.telegram);
    expect(profile.closeCount, 0);
    expect(wire.closeCount, 1);
    await expectLater(session.close(), throwsA(isA<Exception>()));
  });

  test('invalid Telegram API credentials report a typed safe error', () async {
    final wire = _Wire(
      1,
      initial: const td.AuthorizationStateWaitTdlibParameters(),
      request: (request) {
        expect(request, isA<td.SetTdlibParameters>());
        throw td.TdException(
          const td.TdError(code: 400, message: 'API_ID_INVALID'),
          request,
        );
      },
    );
    final session = _session([_Profile(catalogPath)], [wire]);
    addTearDown(session.close);
    await session.start();
    expect(session.stage, SessionStage.failed);
    expect(session.problem, SessionProblem.credentials);
    expect(session.errorCode, 400);
  });
  test(
    'download repairs missing embedded attribution and keeps it through sync and restart',
    () async {
      final title = utf8.encode('Не имя файла');
      final artist = utf8.encode('Автор из тегов');
      final album = utf8.encode('Album');
      List<int> u32(int value) => [
        value & 255,
        value >> 8 & 255,
        value >> 16 & 255,
        value >> 24 & 255,
      ];
      final comments = <int>[...u32(0), ...u32(3)];
      for (final tag in [
        [...ascii.encode('TITLE='), ...title],
        [...ascii.encode('AUTHOR='), ...artist],
        [...ascii.encode('ALBUM='), ...album],
      ]) {
        comments.addAll([...u32(tag.length), ...tag]);
      }
      final file = File('${directory.path}/opaque-cache.bin')
        ..writeAsBytesSync([
          ...ascii.encode('fLaC'),
          0x84,
          comments.length >> 16,
          comments.length >> 8 & 255,
          comments.length & 255,
          ...comments,
        ]);
      final localFile = td.File.fromJson({
        'id': 10,
        'size': file.lengthSync(),
        'expected_size': file.lengthSync(),
        'local': {
          '@type': 'localFile',
          'path': file.path,
          'is_downloading_completed': true,
          'downloaded_size': file.lengthSync(),
          'downloaded_prefix_size': file.lengthSync(),
        },
        'remote': {'@type': 'remoteFile'},
      });
      final wire = _Wire(
        1,
        request: (request) {
          switch (request) {
            case td.SearchChatMessages():
              // Deliberately omit the local path on every sync: a cache miss
              // must not erase the attribution already extracted on download.
              return _page(request.chatId, [30]);
            case td.GetMessage():
              return _page(request.chatId, [request.messageId]).messages.single;
            case td.DownloadFile():
              return localFile;
            default:
              fail('Unexpected request ${request.getConstructor()}');
          }
        },
      );
      final session = _session([_Profile(catalogPath)], [wire]);
      addTearDown(session.close);
      await session.start();
      await session.selectChat(_firstChat);
      await session.sync();
      final before = session.tracks.single;
      expect(before.artist, '');
      expect(await session.download(before), file.path);
      expect(session.tracks.single.artist, 'Автор из тегов');
      expect(session.tracks.single.album, 'Album');
      expect(session.tracks.single.title, 'Track 30');
      expect(session.tracks.single.identity, before.identity);
      await session.sync();
      expect(session.tracks.single.artist, 'Автор из тегов');
      await session.close();
      final saved = Catalog.open(catalogPath);
      addTearDown(saved.close);
      expect(saved.tracks(1, _firstChat.id).single.artist, 'Автор из тегов');
      expect(saved.tracks(1, _firstChat.id).single.album, 'Album');
    },
  );
}

const _firstChat = SourceChat(-20, 'Source one');
const _secondChat = SourceChat(-30, 'Source two');
const _credentials = TelegramCredentials(
  1,
  '0123456789abcdef0123456789abcdef',
  'fixture',
);

List<int> _ids(MusicSession session) => [
  for (final track in session.tracks) track.messageId,
];

Track _track(int chat, int message, [String title = 'Cached']) => Track(
  chatId: chat,
  messageId: message,
  title: title,
  artist: '',
  duration: Duration.zero,
);

td.FoundChatMessages _page(
  int chat,
  List<int> ids, {
  int next = 0,
  String title = 'Track',
}) => td.FoundChatMessages(
  totalCount: ids.length,
  nextFromMessageId: next,
  messages: [
    for (final id in ids)
      td.Message.fromJson({
        'id': id,
        'chat_id': chat,
        'sender_id': {'@type': 'messageSenderUser', 'user_id': 1},
        'can_be_saved': true,
        'content': {
          '@type': 'messageAudio',
          'audio': {
            '@type': 'audio',
            'title': '$title $id',
            'audio': {
              '@type': 'file',
              'id': 10,
              'local': {'@type': 'localFile'},
              'remote': {'@type': 'remoteFile'},
            },
          },
          'caption': {'@type': 'formattedText'},
        },
      }),
  ],
);

LinuxMusicSession _session(List<_Profile> profiles, List<_Wire> wires) {
  var next = 0;
  return LinuxMusicSession.withInfrastructure(
    openProfile: () async => profiles[next],
    openTelegram: (_, _) async =>
        TelegramClient.withTransport(wires[next++], _parameters),
  );
}

final class _Profile implements Profile {
  _Profile(this.catalogPath, {this.prompt = false});

  @override
  final String catalogPath;
  final bool prompt;
  final replacements = <bool>[];
  final closed = Completer<void>();
  int closeCount = 0;

  @override
  String get databaseDirectory => 'fixture-db';
  @override
  String get filesDirectory => 'fixture-files';

  @override
  Future<TelegramCredentials> credentials(
    ReadAuthInput readInput, {
    bool replace = false,
    Future<void>? cancelled,
  }) async {
    replacements.add(replace);
    if (prompt) {
      await readInput(const AuthPrompt(input: AuthInput.apiId));
      await readInput(const AuthPrompt(input: AuthInput.apiHash));
    }
    return _credentials;
  }

  @override
  Future<void> close() async {
    closeCount++;
    if (!closed.isCompleted) closed.complete();
  }
}

final class _Wire implements TelegramTransport {
  _Wire(
    this.account, {
    required this.request,
    this.refusesClose = false,
    td.AuthorizationState initial = const td.AuthorizationStateReady(),
  }) {
    _states = StreamController.broadcast(onListen: () => _states.add(initial));
  }

  final int account;
  final FutureOr<td.TdObject> Function(td.TdFunction<td.TdObject>) request;
  final bool refusesClose;
  late final StreamController<td.AuthorizationState> _states;
  int closeCount = 0;

  @override
  Stream<td.AuthorizationState> get authorizationStates => _states.stream;

  @override
  Future<R> invoke<R extends td.TdObject>(
    td.TdFunction<R> function, {
    Duration? timeout,
  }) async {
    if (function is td.GetMe) {
      return td.User.fromJson({
            'id': account,
            'status': {'@type': 'userStatusEmpty'},
            'type': {'@type': 'userTypeRegular'},
          })
          as R;
    }
    return (await request(function)) as R;
  }

  @override
  Future<void> close() async {
    closeCount++;
    if (refusesClose) throw const TelegramFailure('Fixture close failure.');
    await _states.close();
  }
}

const _parameters = td.SetTdlibParameters(
  useTestDc: false,
  databaseDirectory: 'fixture-db',
  filesDirectory: 'fixture-files',
  databaseEncryptionKey: 'Zml4dHVyZQ==',
  useFileDatabase: true,
  useChatInfoDatabase: true,
  useMessageDatabase: true,
  useSecretChats: false,
  apiId: 1,
  apiHash: 'fixture-hash',
  systemLanguageCode: 'en',
  deviceModel: 'test',
  systemVersion: '',
  applicationVersion: 'test',
);
