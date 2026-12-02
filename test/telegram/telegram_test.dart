import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/library.dart';
import 'package:sone/src/session/session.dart';
import 'package:sone/src/telegram/telegram.dart';
import 'package:tdlib/td_runtime.dart' as td;

void main() {
  test(
    'sign-in recovers from a rejected code and completes email and 2FA',
    () async {
      final wire = _Transport(const td.AuthorizationStateWaitTdlibParameters());
      final telegram = TelegramClient.withTransport(wire, _parameters);
      addTearDown(telegram.close);
      var codeAttempts = 0;
      wire.onRequest = (request) {
        switch (request) {
          case td.SetTdlibParameters():
            wire.states.add(const td.AuthorizationStateWaitPhoneNumber());
          case td.SetAuthenticationPhoneNumber():
            expect(request.phoneNumber, '+10000000000');
            wire.states.add(
              const td.AuthorizationStateWaitEmailAddress(
                allowAppleId: false,
                allowGoogleId: false,
              ),
            );
          case td.SetAuthenticationEmailAddress():
            expect(request.emailAddress, 'fixture@example.test');
            wire.states.add(
              const td.AuthorizationStateWaitEmailCode(
                allowAppleId: false,
                allowGoogleId: false,
                codeInfo: td.EmailAddressAuthenticationCodeInfo(
                  emailAddressPattern: 'private email hint',
                  length: 6,
                ),
              ),
            );
          case td.CheckAuthenticationEmailCode():
            expect(
              (request.code as td.EmailAddressAuthenticationCode).code,
              '000111',
            );
            wire.states.add(
              const td.AuthorizationStateWaitCode(
                codeInfo: td.AuthenticationCodeInfo(
                  phoneNumber: '+10000000000',
                  type: td.AuthenticationCodeTypeTelegramMessage(length: 5),
                  timeout: 0,
                ),
              ),
            );
          case td.CheckAuthenticationCode():
            if (++codeAttempts == 1) {
              expect(request.code, '11000');
              throw td.TdException(
                const td.TdError(code: 400, message: 'PHONE_CODE_INVALID'),
                request,
              );
            }
            expect(request.code, '22000');
            wire.states.add(
              const td.AuthorizationStateWaitPassword(
                passwordHint: 'private password hint',
                hasRecoveryEmailAddress: false,
                hasPassportData: false,
                recoveryEmailAddressPattern: '',
              ),
            );
          case td.CheckAuthenticationPassword():
            expect(request.password, '  fixture password  ');
            wire.states.add(const td.AuthorizationStateReady());
          default:
            fail('Unexpected request ${request.getConstructor()}');
        }
        return const td.Ok();
      };

      final prompts = <AuthPrompt>[];
      final entries = [
        ' +10000000000 ',
        ' fixture@example.test ',
        ' 000111 ',
        '11000',
        '22000',
        '  fixture password  ',
      ];
      await telegram.authorize((prompt) async {
        prompts.add(prompt);
        return SubmitAuthValue(entries[prompts.length - 1]);
      });
      expect(prompts.map((prompt) => prompt.input), [
        AuthInput.phone,
        AuthInput.email,
        AuthInput.emailCode,
        AuthInput.code,
        AuthInput.code,
        AuthInput.password,
      ]);
      expect(prompts[2].delivery?.channel, AuthCodeChannel.email);
      expect(prompts[2].canResend, isTrue);
      expect(prompts[3].delivery?.channel, AuthCodeChannel.telegram);
      expect(prompts[3].canResend, isFalse);
      expect(prompts[4].rejected, isTrue);
      expect(prompts[4].errorCode, 400);
    },
  );

  test(
    'terminal native sign-in error exposes only its operation and code',
    () async {
      final wire = _Transport(const td.AuthorizationStateWaitPhoneNumber());
      final telegram = TelegramClient.withTransport(wire, _parameters);
      addTearDown(telegram.close);
      wire.onRequest = (request) => throw td.TdException(
        const td.TdError(code: 429, message: 'sensitive native detail'),
        request,
      );
      var prompts = 0;
      await expectLater(
        telegram.authorize((_) async {
          prompts++;
          return const SubmitAuthValue('fixture-secret');
        }),
        throwsA(
          isA<TelegramFailure>()
              .having((error) => error.code, 'code', 429)
              .having(
                (error) => error.message,
                'message',
                'Submitting the Telegram phone number failed (Telegram code 429).',
              ),
        ),
      );
      expect(prompts, 1);
    },
  );

  test(
    'closing during a secret prompt ends authorization without submitting it',
    () async {
      final wire = _Transport(const td.AuthorizationStateWaitPhoneNumber());
      final telegram = TelegramClient.withTransport(wire, _parameters);
      final prompted = Completer<void>();
      final input = Completer<AuthAction>();
      var requests = 0;
      wire.onRequest = (_) {
        requests++;
        return const td.Ok();
      };
      final result = expectLater(
        telegram.authorize((_) {
          prompted.complete();
          return input.future;
        }),
        throwsA(isA<TelegramFailure>()),
      );
      await prompted.future;
      await Future.wait([telegram.close(), telegram.close(), result]);
      input.complete(const SubmitAuthValue('fixture-secret'));
      await Future<void>.delayed(Duration.zero);
      expect(requests, 0);
      expect(wire.closeCount, 1);
    },
  );

  test(
    'another number replaces a pending challenge without submitting a code',
    () async {
      final wire = _Transport(_appCodeWithSmsFallback);
      final telegram = TelegramClient.withTransport(wire, _parameters);
      addTearDown(telegram.close);
      wire.onRequest = (request) {
        switch (request) {
          case td.SetAuthenticationPhoneNumber():
            expect(request.phoneNumber, '+12222222222');
            wire.states.add(
              const td.AuthorizationStateWaitCode(
                codeInfo: td.AuthenticationCodeInfo(
                  phoneNumber: '+12222222222',
                  type: td.AuthenticationCodeTypeSms(length: 6),
                  timeout: 0,
                ),
              ),
            );
          case td.CheckAuthenticationCode():
            expect(request.code, '222222');
            wire.states.add(const td.AuthorizationStateReady());
          default:
            fail('Unexpected request ${request.getConstructor()}');
        }
        return const td.Ok();
      };
      await telegram.authorize((prompt) async {
        if (prompt.input == AuthInput.phone) {
          return const SubmitAuthValue(' +12222222222 ');
        }
        return switch (prompt.delivery?.channel) {
          AuthCodeChannel.telegram => const ChangeAuthPhoneNumber(),
          AuthCodeChannel.sms => const SubmitAuthValue('222222'),
          _ => fail('Unexpected prompt ${prompt.input}'),
        };
      });
    },
  );

  test(
    'resend waits for eligibility and uses the new Telegram challenge',
    () async {
      final wire = _Transport(_appCodeWithSmsFallback);
      final telegram = TelegramClient.withTransport(wire, _parameters);
      addTearDown(telegram.close);
      var resends = 0;
      wire.onRequest = (request) {
        switch (request) {
          case td.ResendAuthenticationCode():
            expect(++resends, 1);
            wire.states.add(
              const td.AuthorizationStateWaitCode(
                codeInfo: td.AuthenticationCodeInfo(
                  phoneNumber: '+10000000000',
                  type: td.AuthenticationCodeTypeSms(length: 6),
                  nextType: td.AuthenticationCodeTypeCall(length: 6),
                  timeout: 90,
                ),
              ),
            );
          case td.CheckAuthenticationCode():
            expect(request.code, '222222');
            wire.states.add(const td.AuthorizationStateReady());
          default:
            fail('Unexpected request ${request.getConstructor()}');
        }
        return const td.Ok();
      };

      await telegram.authorize((prompt) async {
        switch (prompt.delivery!.channel) {
          case AuthCodeChannel.telegram:
            expect(prompt.delivery?.nextChannel, AuthCodeChannel.sms);
            expect(prompt.canResend, isTrue);
            return const ResendAuthCode();
          case AuthCodeChannel.sms:
            expect(prompt.delivery?.nextChannel, AuthCodeChannel.voiceCall);
            expect(prompt.canResend, isFalse);
            if (prompt.resendFailure == null) return const ResendAuthCode();
            expect(prompt.resendFailure, AuthResendFailure.unavailable);
            return const SubmitAuthValue('222222');
          default:
            fail('Unexpected delivery method');
        }
      });
      expect(resends, 1);
    },
  );

  test('rate-limited resend leaves the existing code usable', () async {
    final wire = _Transport(_appCodeWithSmsFallback);
    final telegram = TelegramClient.withTransport(wire, _parameters);
    addTearDown(telegram.close);
    wire.onRequest = (request) {
      switch (request) {
        case td.ResendAuthenticationCode():
          throw td.TdException(
            const td.TdError(code: 429, message: 'Fixture rate limit'),
            request,
          );
        case td.CheckAuthenticationCode():
          expect(request.code, '11111');
          wire.states.add(const td.AuthorizationStateReady());
        default:
          fail('Unexpected request ${request.getConstructor()}');
      }
      return const td.Ok();
    };

    await telegram.authorize((prompt) async {
      if (prompt.resendFailure == null) return const ResendAuthCode();
      expect(prompt.resendFailure, AuthResendFailure.rateLimited);
      expect(prompt.canResend, isFalse);
      expect(prompt.rejected, isFalse);
      expect(prompt.delivery?.channel, AuthCodeChannel.telegram);
      return const SubmitAuthValue('11111');
    });
  });

  test(
    'configured login email is shown without offering setup resend',
    () async {
      final wire = _Transport(
        const td.AuthorizationStateWaitEmailCode(
          allowAppleId: false,
          allowGoogleId: false,
          codeInfo: td.EmailAddressAuthenticationCodeInfo(
            emailAddressPattern: 'm***@example.test',
            length: 6,
          ),
        ),
      );
      final telegram = TelegramClient.withTransport(wire, _parameters);
      addTearDown(telegram.close);
      wire.onRequest = (request) {
        expect(request, isA<td.CheckAuthenticationEmailCode>());
        wire.states.add(const td.AuthorizationStateReady());
        return const td.Ok();
      };

      await telegram.authorize((prompt) async {
        expect(prompt.delivery?.channel, AuthCodeChannel.email);
        expect(prompt.delivery?.destination, 'm***@example.test');
        expect(prompt.canResend, isFalse);
        return const SubmitAuthValue('111111');
      });
    },
  );

  test(
    'chooser keeps Saved Messages and excludes secret or protected sources',
    () async {
      const account = 7000000000;
      final wire = _Transport();
      final telegram = TelegramClient.withTransport(wire, _parameters);
      addTearDown(telegram.close);
      wire.onRequest = (request) {
        switch (request) {
          case td.GetMe():
            return td.User.fromJson({
              'id': account,
              'status': {'@type': 'userStatusEmpty'},
              'type': {'@type': 'userTypeRegular'},
            });
          case td.CreatePrivateChat():
            expect(request.userId, account);
            return _chat(account);
          case td.GetChats():
            return const td.Chats(totalCount: 2, chatIds: [account, 101]);
          case td.SearchChatsOnServer():
            expect(request.query, 'music');
            return const td.Chats(totalCount: 4, chatIds: [101, 102, 103, 101]);
          case td.GetChat():
            return _chat(
              request.chatId,
              secret: request.chatId == 102,
              protected: request.chatId == 103,
            );
          default:
            fail('Unexpected request ${request.getConstructor()}');
        }
      };
      expect(await telegram.accountId(), account);
      for (final query in ['', ' music ']) {
        final chats = await telegram.chats(query: query);
        expect(chats.map((chat) => (chat.id, chat.title)), [
          (account, 'Saved Messages'),
          (101, 'Chat 101'),
        ]);
        expect(chats.first.isSavedMessages, isTrue);
        expect(chats.last.isSavedMessages, isFalse);
      }
    },
  );

  test('index advances through empty, short, and overlapping pages', () async {
    final wire = _Transport();
    final telegram = TelegramClient.withTransport(wire, _parameters);
    addTearDown(telegram.close);
    wire.onRequest = (request) {
      final search = request as td.SearchChatMessages;
      expect(search.chatId, _chatId);
      expect(search.filter, isA<td.SearchMessagesFilterAudio>());
      return switch (search.fromMessageId) {
        0 => td.FoundChatMessages(
          totalCount: -1,
          messages: [
            _message(100, canBeSaved: false),
            _message(95, autoDeleteIn: 60),
            _message(80, title: '  First song  '),
            _message(70),
          ],
          nextFromMessageId: 70,
        ),
        70 => const td.FoundChatMessages(
          totalCount: 2000,
          messages: [],
          nextFromMessageId: 65,
        ),
        65 => td.FoundChatMessages(
          totalCount: 1,
          messages: [_message(70), _message(60)],
          nextFromMessageId: 0,
        ),
        _ => fail('Unexpected pagination cursor'),
      };
    };

    final pages = await telegram.index(_chatId).toList();
    expect(pages.map((page) => page.map((track) => track.messageId)), [
      [80, 70],
      [],
      [60],
    ]);
    expect(pages.first.first.title, 'First song');
    expect(pages.last.single.title, 'file-60.mp3');
    expect(pages.last.single.artist, 'Fixture performer');
    expect(pages.last.single.duration, const Duration(seconds: 93));
  });

  test(
    'index fills missing performer only from complete cached tags without downloading',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'sone-telegram-tags-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final payload = [3, ...utf8.encode('Исполнитель')];
      final frame = [
        ...ascii.encode('TPE2'),
        0,
        0,
        0,
        payload.length,
        0,
        0,
        ...payload,
      ];
      final cached = File('${directory.path}/opaque-cache.bin')
        ..writeAsBytesSync([
          ...ascii.encode('ID3'),
          3,
          0,
          0,
          0,
          0,
          0,
          frame.length,
          ...frame,
        ]);
      final wire = _Transport();
      final telegram = TelegramClient.withTransport(wire, _parameters);
      addTearDown(telegram.close);
      wire.onRequest = (request) {
        expect(request, isA<td.SearchChatMessages>());
        return td.FoundChatMessages(
          totalCount: 4,
          nextFromMessageId: 0,
          messages: [
            _message(
              80,
              title: 'Server title',
              performer: '',
              audioFile: _file(1, path: cached.path, complete: true),
            ),
            _message(
              70,
              performer: 'Explicit performer',
              audioFile: _file(2, path: cached.path, complete: true),
            ),
            _message(
              60,
              performer: '',
              audioFile: _file(3, path: cached.path, complete: false),
            ),
            _message(
              50,
              performer: '',
              audioFile: _file(
                4,
                path: '${directory.path}/Missing Artist - Cache.mp3',
                complete: true,
              ),
            ),
          ],
        );
      };
      final tracks = (await telegram.index(_chatId).toList()).single;
      expect(tracks.map((track) => track.artist), [
        'Исполнитель',
        'Explicit performer',
        '',
        '',
      ]);
      expect(tracks.first.title, 'Server title');
      expect(tracks.last.title, 'file-50.mp3');
    },
  );

  test('a repeated next cursor fails rather than looping', () async {
    final wire = _Transport();
    final telegram = TelegramClient.withTransport(wire, _parameters);
    addTearDown(telegram.close);
    wire.onRequest = (_) => const td.FoundChatMessages(
      totalCount: -1,
      messages: [],
      nextFromMessageId: 70,
    );
    await expectLater(
      telegram.index(_chatId),
      emitsInOrder([isEmpty, emitsError(isA<TelegramFailure>()), emitsDone]),
    );
  });

  test(
    'an indexed message that becomes protected cannot start a download',
    () async {
      final wire = _Transport();
      final telegram = TelegramClient.withTransport(wire, _parameters);
      addTearDown(telegram.close);
      var transfers = 0;
      wire.onRequest = (request) {
        if (request is td.GetMessage) {
          return _message(_track.messageId, canBeSaved: false);
        }
        transfers++;
        return _file(42);
      };
      await expectLater(
        telegram.download(_track),
        throwsA(isA<TelegramFailure>()),
      );
      expect(transfers, 0);
    },
  );

  test(
    'download resolves current file ID and will not return partial audio',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'sone-telegram-fixture-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final local = await File(
        '${directory.path}/song.mp3',
      ).writeAsBytes([1, 2, 3]);
      final wire = _Transport();
      final telegram = TelegramClient.withTransport(wire, _parameters);
      addTearDown(telegram.close);
      var complete = false;
      wire.onRequest = (request) {
        switch (request) {
          case td.GetMessage():
            expect(
              (request.chatId, request.messageId),
              (_chatId, _track.messageId),
            );
            return _message(_track.messageId, fileId: 42);
          case td.DownloadFile():
            expect(request.fileId, 42);
            expect(request.synchronous, isTrue);
            expect((request.offset, request.limit), (0, 0));
            return _file(42, path: local.path, complete: complete);
          default:
            fail('Unexpected request ${request.getConstructor()}');
        }
      };
      await expectLater(
        telegram.download(_track),
        throwsA(isA<TelegramFailure>()),
      );
      complete = true;
      expect(await telegram.download(_track), local.path);
      await local.delete();
      await expectLater(
        telegram.download(_track),
        throwsA(isA<TelegramFailure>()),
      );
    },
  );

  test('coalesces downloads by chat and message, not message alone', () async {
    final directory = await Directory.systemTemp.createTemp('sone-download-');
    addTearDown(() => directory.delete(recursive: true));
    final localA = await File('${directory.path}/a').writeAsBytes([1, 2, 3]);
    final localB = await File('${directory.path}/b').writeAsBytes([4, 5, 6]);
    final lookups = <int>[];
    final wire = _Transport();
    final telegram = TelegramClient.withTransport(wire, _parameters);
    addTearDown(telegram.close);
    const other = Track(
      chatId: -456,
      messageId: 60,
      title: '',
      artist: '',
      duration: Duration.zero,
    );
    wire.onRequest = (request) {
      switch (request) {
        case td.GetMessage():
          lookups.add(request.chatId);
          return _message(
            request.messageId,
            chatId: request.chatId,
            fileId: request.chatId == _chatId ? 21 : 22,
          );
        case td.DownloadFile():
          return _file(
            request.fileId,
            path: request.fileId == 21 ? localA.path : localB.path,
            complete: true,
          );
        default:
          fail('Unexpected request ${request.getConstructor()}');
      }
    };
    expect(
      await Future.wait([
        telegram.download(_track),
        telegram.download(_track),
        telegram.download(other),
      ]),
      [localA.path, localA.path, localB.path],
    );
    expect(lookups, [_chatId, other.chatId]);
  });

  test('download timeout requests active transfer cancellation', () async {
    final wire = _Transport();
    final telegram = TelegramClient.withTransport(wire, _parameters);
    addTearDown(telegram.close);
    final cancelled = <int>[];
    wire.onRequest = (request) => switch (request) {
      td.GetMessage() => _message(_track.messageId, fileId: 42),
      td.DownloadFile() => throw TimeoutException('native details'),
      td.CancelDownloadFile() => _cancel(request, cancelled),
      _ => fail('Unexpected request ${request.getConstructor()}'),
    };
    await expectLater(
      telegram.download(_track),
      throwsA(
        isA<TelegramFailure>().having(
          (error) => error.message,
          'message',
          'Downloading Telegram audio timed out.',
        ),
      ),
    );
    expect(cancelled, [42]);
  });

  test('shutdown cancels audio before closing the session', () async {
    final wire = _Transport();
    final telegram = TelegramClient.withTransport(wire, _parameters);
    final started = Completer<void>();
    final transfer = Completer<td.File>();
    final cancelled = <int>[];
    wire.onRequest = (request) {
      switch (request) {
        case td.GetMessage():
          return _message(_track.messageId, fileId: 42);
        case td.DownloadFile():
          started.complete();
          return transfer.future;
        case td.CancelDownloadFile():
          expect(wire.closeCount, 0);
          final reply = _cancel(request, cancelled);
          transfer.complete(_file(42));
          return reply;
        default:
          fail('Unexpected request ${request.getConstructor()}');
      }
    };
    final result = expectLater(
      telegram.download(_track),
      throwsA(isA<TelegramFailure>()),
    );
    await started.future;
    await telegram.close();
    await result;
    expect(cancelled, [42]);
    expect(wire.closeCount, 1);
  });
}

final class _Transport implements TelegramTransport {
  _Transport([td.AuthorizationState? initial]) {
    states = StreamController.broadcast(
      onListen: () {
        if (initial != null) states.add(initial);
      },
    );
  }

  late final StreamController<td.AuthorizationState> states;
  late FutureOr<td.TdObject> Function(td.TdFunction<td.TdObject>) onRequest;
  int closeCount = 0;

  @override
  Stream<td.AuthorizationState> get authorizationStates => states.stream;

  @override
  Future<R> invoke<R extends td.TdObject>(
    td.TdFunction<R> request, {
    Duration? timeout,
  }) async => (await onRequest(request)) as R;

  @override
  Future<void> close() async {
    closeCount++;
    await states.close();
  }
}

const _appCodeWithSmsFallback = td.AuthorizationStateWaitCode(
  codeInfo: td.AuthenticationCodeInfo(
    phoneNumber: '+10000000000',
    type: td.AuthenticationCodeTypeTelegramMessage(length: 5),
    nextType: td.AuthenticationCodeTypeSms(length: 5),
    timeout: 0,
  ),
);

const _chatId = -123;
const _track = Track(
  chatId: _chatId,
  messageId: 60,
  title: '',
  artist: '',
  duration: Duration.zero,
);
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

td.Chat _chat(int id, {bool secret = false, bool protected = false}) =>
    td.Chat.fromJson({
      'id': id,
      'type': {
        '@type': secret ? 'chatTypeSecret' : 'chatTypePrivate',
        'user_id': id,
      },
      'title': 'Chat $id',
      'has_protected_content': protected,
      'permissions': <String, dynamic>{},
      'notification_settings': <String, dynamic>{},
      'available_reactions': {'@type': 'chatAvailableReactionsAll'},
      'video_chat': <String, dynamic>{},
    });

// Generated JSON fills scalar defaults while these fixtures supply all nested
// objects the parsing boundary requires.
td.Message _message(
  int id, {
  int chatId = _chatId,
  String title = '',
  String performer = ' Fixture performer ',
  td.File? audioFile,
  int fileId = 21,
  bool canBeSaved = true,
  int autoDeleteIn = 0,
}) => td.Message.fromJson({
  'id': id,
  'chat_id': chatId,
  'can_be_saved': canBeSaved,
  'auto_delete_in': autoDeleteIn,
  'sender_id': const td.MessageSenderUser(userId: 123).toJson(),
  'content': td.MessageAudio(
    audio: td.Audio(
      duration: 93,
      title: title,
      performer: performer,
      fileName: 'file-$id.mp3',
      mimeType: 'audio/mpeg',
      externalAlbumCovers: const [],
      audio: audioFile ?? _file(fileId),
    ),
    caption: const td.FormattedText(text: '', entities: []),
  ).toJson(),
});

td.File _file(int id, {String path = '', bool complete = false}) => td.File(
  id: id,
  size: 3,
  expectedSize: 3,
  local: td.LocalFile(
    path: path,
    canBeDownloaded: true,
    canBeDeleted: true,
    isDownloadingActive: !complete,
    isDownloadingCompleted: complete,
    downloadOffset: 0,
    downloadedPrefixSize: complete ? 3 : 1,
    downloadedSize: complete ? 3 : 1,
  ),
  remote: const td.RemoteFile(
    id: '',
    uniqueId: '',
    isUploadingActive: false,
    isUploadingCompleted: true,
    uploadedSize: 3,
  ),
);

td.Ok _cancel(td.CancelDownloadFile request, List<int> cancelled) {
  expect(request.onlyIfPending, isFalse);
  cancelled.add(request.fileId);
  return const td.Ok();
}
