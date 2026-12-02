import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:tdlib/td_runtime.dart' as td;

import '../library.dart';
import '../local/audio_metadata.dart';
import '../session/session.dart';

enum TelegramFailureKind { operation, credentials, unsupportedAuthorization }

/// A user-facing error that never contains native error text or credentials.
final class TelegramFailure implements Exception {
  const TelegramFailure(
    this.message, {
    this.code,
    this.kind = TelegramFailureKind.operation,
  }) : _retryable = false,
       _timedOut = false;

  const TelegramFailure._(
    this.message, {
    this.code,
    this.kind = TelegramFailureKind.operation,
    bool retryable = false,
    bool timedOut = false,
  }) : _retryable = retryable,
       _timedOut = timedOut;

  final String message;
  final int? code;
  final TelegramFailureKind kind;
  final bool _retryable;
  final bool _timedOut;

  @override
  String toString() => message;
}

/// The typed TDLib boundary; fixtures can drive the same adapter without FFI.
abstract interface class TelegramTransport {
  Stream<td.AuthorizationState> get authorizationStates;

  Future<R> invoke<R extends td.TdObject>(
    td.TdFunction<R> request, {
    Duration? timeout,
  });

  Future<void> close();
}

final class TelegramClient {
  TelegramClient.withTransport(this._transport, this._parameters);

  static const _chatLimit = 50;
  static const _closedError = TelegramFailure('Telegram is closing or closed.');
  static Future<td.TdRuntime>? _startingRuntime;

  final TelegramTransport _transport;
  final td.SetTdlibParameters _parameters;
  final _shutdown = Completer<void>();
  final _downloads = <(int, int), Future<String>>{};
  final _transfers = <int, Future<String>>{};
  Future<void>? _closing;
  bool _authorizing = false;
  int? _accountId;

  static Future<TelegramClient> open({
    required String databaseDirectory,
    required String filesDirectory,
    required int apiId,
    required String apiHash,
    required String databaseKey,
  }) async {
    final String key;
    try {
      // TDLib's JSON interface expects bytes encoded as base64. The generated
      // request writes the string verbatim; it does not encode it again.
      final bytes = base64.decode(databaseKey);
      if (bytes.isEmpty) throw const FormatException();
      key = base64.encode(bytes);
    } on FormatException {
      throw const TelegramFailure('The Telegram database key is invalid.');
    }

    final parameters = td.SetTdlibParameters(
      useTestDc: false,
      databaseDirectory: Directory(databaseDirectory).absolute.path,
      filesDirectory: Directory(filesDirectory).absolute.path,
      databaseEncryptionKey: key,
      useFileDatabase: true,
      useChatInfoDatabase: true,
      useMessageDatabase: true,
      useSecretChats: false,
      apiId: apiId,
      apiHash: apiHash,
      systemLanguageCode: 'en',
      deviceModel: 'Linux desktop',
      systemVersion: '',
      applicationVersion: '0.1.0',
    );

    td.TdRuntime? runtime;
    try {
      runtime = await _startRuntime();
      // The chooser takes snapshots, and downloads use a correlated response.
      // Of the updates that can be filtered, none are needed by this adapter.
      runtime.setUpdateFilter(const <String>{});
      return TelegramClient.withTransport(
        _RuntimeTransport(runtime, runtime.createClient()),
        parameters,
      );
    } on td.TdException catch (error) {
      throw _nativeError('Starting Telegram', error.code);
    } on td.TdVersionMismatchException {
      throw const TelegramFailure(
        'The native TDLib version does not match tdlib 1.8.70.',
      );
    } on TelegramFailure {
      rethrow;
    } catch (_) {
      if (runtime != null) {
        await runtime
            .close()
            .timeout(const Duration(seconds: 20))
            .catchError((Object _) {});
      }
      throw const TelegramFailure(
        'Could not start Telegram; check the native TDLib installation.',
      );
    }
  }

  static Future<td.TdRuntime> _startRuntime() {
    if (_startingRuntime != null) {
      throw const TelegramFailure('Telegram is still starting.');
    }
    var abandoned = false;
    final opening = td.TdRuntime.start(logVerbosityLevel: 0)
        .then((runtime) async {
          if (!abandoned) return runtime;
          // A timed-out runtime has no client and hasn't touched the profile.
          // Do not let a retry share it while it is being torn down.
          await runtime.close();
          throw const TelegramFailure('Starting Telegram timed out.');
        })
        .whenComplete(() => _startingRuntime = null);
    _startingRuntime = opening;
    return opening.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        abandoned = true;
        throw const TelegramFailure('Starting Telegram timed out.');
      },
    );
  }

  /// Checks the native library without constructing a client or opening a database.
  static Future<String> nativeVersion() async {
    try {
      td.TdRuntime.execute(const td.SetLogVerbosityLevel(newVerbosityLevel: 0));
      td.TdRuntime.verifyNativeVersion();
      final version = td.TdRuntime.execute(const td.GetOption(name: 'version'));
      if (version is td.OptionValueString && version.value.isNotEmpty) {
        return version.value;
      }
      throw const TelegramFailure('TDLib did not report its version.');
    } on TelegramFailure {
      rethrow;
    } on td.TdException catch (error) {
      throw _nativeError('Checking the native TDLib version', error.code);
    } on td.TdVersionMismatchException {
      throw const TelegramFailure(
        'The native TDLib version does not match tdlib 1.8.70.',
      );
    } catch (_) {
      throw const TelegramFailure('Could not load the native TDLib library.');
    }
  }

  Future<void> authorize(ReadAuthAction readInput) async {
    _checkOpen();
    if (_authorizing) {
      throw const TelegramFailure('Telegram sign-in is already running.');
    }
    _authorizing = true;
    final states = StreamIterator(_transport.authorizationStates);
    try {
      await Future.any<void>([
        _authorize(states, readInput),
        _shutdown.future.then<void>((_) => throw _closedError),
      ]);
    } on TelegramFailure {
      rethrow;
    } on TimeoutException {
      throw const TelegramFailure(
        'Waiting for the Telegram sign-in state timed out.',
      );
    } catch (_) {
      throw const TelegramFailure('Could not read the Telegram sign-in state.');
    } finally {
      try {
        await states.cancel().timeout(
          const Duration(seconds: 3),
          onTimeout: () {},
        );
      } finally {
        _authorizing = false;
      }
    }
  }

  Future<void> _authorize(
    StreamIterator<td.AuthorizationState> states,
    ReadAuthAction readInput,
  ) async {
    // TDLib resends email verification only while setting up the address.
    // For a preconfigured login email its internal address is empty.
    var verifyingNewEmail = false;
    while (await states.moveNext().timeout(const Duration(seconds: 30))) {
      _checkOpen();
      final state = states.current;
      switch (state) {
        case td.AuthorizationStateWaitTdlibParameters():
          await _request('Opening the Telegram session database', _parameters);
        case td.AuthorizationStateWaitPhoneNumber():
          await _readPhoneNumber(readInput);
        case td.AuthorizationStateWaitCode(:final codeInfo):
          final action = await _credential(
            readInput,
            AuthInput.code,
            'Checking the Telegram login code',
            (value) => td.CheckAuthenticationCode(code: value.trim()),
            const {'PHONE_CODE_INVALID', 'PHONE_CODE_EMPTY', 'CODE_INVALID'},
            delivery: _phoneCodeDelivery(codeInfo),
          );
          if (action is ChangeAuthPhoneNumber) verifyingNewEmail = false;
        case td.AuthorizationStateWaitPassword():
          await _credential(
            readInput,
            AuthInput.password,
            'Checking the Telegram password',
            (value) => td.CheckAuthenticationPassword(password: value),
            const {'PASSWORD_HASH_INVALID'},
          );
        case td.AuthorizationStateWaitEmailAddress():
          final action = await _credential(
            readInput,
            AuthInput.email,
            'Submitting the Telegram email address',
            (value) =>
                td.SetAuthenticationEmailAddress(emailAddress: value.trim()),
            const {'EMAIL_INVALID', 'EMAIL_ADDRESS_INVALID'},
          );
          verifyingNewEmail = action is SubmitAuthValue;
        case td.AuthorizationStateWaitEmailCode(:final codeInfo):
          final action = await _credential(
            readInput,
            AuthInput.emailCode,
            'Checking the Telegram email code',
            (value) => td.CheckAuthenticationEmailCode(
              code: td.EmailAddressAuthenticationCode(code: value.trim()),
            ),
            const {
              'CODE_INVALID',
              'EMAIL_CODE_INVALID',
              'EMAIL_VERIFICATION_CODE_INVALID',
            },
            delivery: AuthCodeDelivery(
              channel: AuthCodeChannel.email,
              destination: codeInfo.emailAddressPattern.isEmpty
                  ? null
                  : codeInfo.emailAddressPattern,
              nextChannel: verifyingNewEmail ? AuthCodeChannel.email : null,
            ),
          );
          if (action is! ResendAuthCode) verifyingNewEmail = false;
        case td.AuthorizationStateReady():
          return;
        case td.AuthorizationStateWaitOtherDeviceConfirmation():
          throw const TelegramFailure(
            'Telegram requires confirmation on another device; QR sign-in is not supported here.',
            kind: TelegramFailureKind.unsupportedAuthorization,
          );
        case td.AuthorizationStateWaitPremiumPurchase():
          throw const TelegramFailure(
            'Telegram requires a purchase to sign in. Complete it in an official Telegram client.',
            kind: TelegramFailureKind.unsupportedAuthorization,
          );
        case td.AuthorizationStateWaitRegistration():
          throw const TelegramFailure(
            'Register the account in an official Telegram client before signing in here.',
            kind: TelegramFailureKind.unsupportedAuthorization,
          );
        case td.AuthorizationStateLoggingOut():
          throw const TelegramFailure(
            'Telegram is signing out. Restart to sign in again.',
          );
        case td.AuthorizationStateClosing() || td.AuthorizationStateClosed():
          throw _closedError;
        case td.UndecodedAuthorizationState():
          throw const TelegramFailure(
            'Telegram reported an unsupported sign-in state; check the native TDLib version.',
            kind: TelegramFailureKind.unsupportedAuthorization,
          );
      }
    }
    throw const TelegramFailure(
      'Telegram stopped reporting the sign-in state.',
    );
  }

  Future<AuthAction> _readPhoneNumber(ReadAuthAction readInput) => _credential(
    readInput,
    AuthInput.phone,
    'Submitting the Telegram phone number',
    (value) => td.SetAuthenticationPhoneNumber(phoneNumber: value.trim()),
    const {'PHONE_NUMBER_INVALID'},
  );

  static AuthCodeDelivery _phoneCodeDelivery(td.AuthenticationCodeInfo info) {
    final next = info.nextType;
    final type = info.type;
    return AuthCodeDelivery(
      channel: _codeChannel(type),
      destination: type is td.AuthenticationCodeTypeFragment
          ? _fragmentLink(type.url)
          : null,
      codeLength: type is td.AuthenticationCodeTypeMissedCall
          ? type.length
          : null,
      nextChannel: next == null ? null : _codeChannel(next),
      resendAt: next != null && info.timeout > 0
          ? DateTime.now().add(Duration(seconds: info.timeout))
          : null,
    );
  }

  static AuthCodeChannel _codeChannel(td.AuthenticationCodeType type) =>
      switch (type) {
        td.AuthenticationCodeTypeTelegramMessage() => AuthCodeChannel.telegram,
        td.AuthenticationCodeTypeSms() ||
        td.AuthenticationCodeTypeSmsWord() ||
        td.AuthenticationCodeTypeSmsPhrase() => AuthCodeChannel.sms,
        td.AuthenticationCodeTypeCall() => AuthCodeChannel.voiceCall,
        td.AuthenticationCodeTypeFlashCall() => AuthCodeChannel.flashCall,
        td.AuthenticationCodeTypeMissedCall() => AuthCodeChannel.missedCall,
        td.AuthenticationCodeTypeFragment() => AuthCodeChannel.fragment,
        td.AuthenticationCodeTypeFirebaseAndroid() ||
        td.AuthenticationCodeTypeFirebaseIos() => AuthCodeChannel.firebaseSms,
        td.UndecodedAuthenticationCodeType() => AuthCodeChannel.unknown,
      };

  static String? _fragmentLink(String value) {
    final uri = Uri.tryParse(value);
    return uri != null &&
            uri.scheme == 'https' &&
            uri.host == 'fragment.com' &&
            uri.userInfo.isEmpty &&
            !uri.hasPort
        ? uri.toString()
        : null;
  }

  Future<AuthAction> _credential(
    ReadAuthAction readInput,
    AuthInput input,
    String operation,
    td.TdFunction<td.Ok> Function(String value) request,
    Set<String> retryOn, {
    AuthCodeDelivery? delivery,
  }) async {
    int? rejectedCode;
    AuthResendFailure? resendFailure;
    var attempts = 0;
    while (true) {
      final prompt = AuthPrompt(
        input: input,
        rejected: rejectedCode != null,
        errorCode: rejectedCode,
        delivery: delivery,
        resendFailure: resendFailure,
      );
      final AuthAction action;
      try {
        action = await readInput(prompt);
      } catch (_) {
        throw const TelegramFailure('Telegram sign-in input ended.');
      }
      _checkOpen();
      switch (action) {
        case ChangeAuthPhoneNumber():
          if (!prompt.canChangePhoneNumber) continue;
          // TDLib allows replacing the number in a pending sign-in. Do not
          // restart the client: it may restore the old challenge from disk.
          await _readPhoneNumber(readInput);
          return action;
        case ResendAuthCode():
          if (!prompt.canResend) {
            resendFailure ??= AuthResendFailure.unavailable;
            continue;
          }
          try {
            await _request(
              'Resending the Telegram login code',
              const td.ResendAuthenticationCode(),
            );
            // TDLib publishes a fresh authorization state, even for the
            // same delivery method. Don't assume what it actually chose.
            return action;
          } on TelegramFailure catch (failure) {
            // A timed-out request can still complete inside TDLib. Close the
            // session instead of accepting input for an uncertain challenge.
            if (failure._timedOut || _shutdown.isCompleted) rethrow;
            resendFailure = switch (failure.code) {
              420 || 429 => AuthResendFailure.rateLimited,
              _ => AuthResendFailure.failed,
            };
          }
        case SubmitAuthValue(:final value):
          try {
            attempts++;
            await _request(operation, request(value), retryOn: retryOn);
            return action;
          } on TelegramFailure catch (failure) {
            if (!failure._retryable || attempts >= 3) rethrow;
            rejectedCode = failure.code;
          }
      }
    }
  }

  Future<void> signOut() async {
    final states = StreamIterator(_transport.authorizationStates);
    try {
      // Subscribe before requesting logout so a fast Closed update cannot
      // race past us. A successful LogOut response alone isn't enough.
      final first = states.moveNext();
      first.ignore();
      const timeout = Duration(seconds: 30);
      await _request(
        'Signing out of Telegram',
        const td.LogOut(),
        timeout: timeout,
      );
      await (() async {
        if (await first) {
          do {
            if (states.current is td.AuthorizationStateClosed) return;
          } while (await states.moveNext());
        }
        throw const TelegramFailure(
          'Telegram ended before confirming sign-out.',
        );
      })().timeout(
        timeout,
        onTimeout: () =>
            throw const TelegramFailure('Telegram did not confirm sign-out.'),
      );
    } finally {
      await states.cancel();
    }
  }

  Future<int> accountId() async {
    _checkOpen();
    final known = _accountId;
    if (known != null) return known;
    final user = await _request(
      'Reading the Telegram account',
      const td.GetMe(),
    );
    if (user.id <= 0) {
      throw const TelegramFailure(
        'Telegram did not return a valid account ID.',
      );
    }
    return _accountId = user.id;
  }

  Future<List<SourceChat>> chats({required String query}) async {
    final saved = await _request(
      'Opening Saved Messages',
      td.CreatePrivateChat(userId: await accountId(), force: true),
    );
    final term = query.trim();
    final response = term.isEmpty
        ? await _recentChats()
        : await _request(
            'Searching Telegram chats',
            td.SearchChatsOnServer(query: term, limit: _chatLimit),
          );
    final ids = <int>{};
    for (final id in response.chatIds) {
      if (id != 0 && id != saved.id) ids.add(id);
      if (ids.length == _chatLimit - 1) break;
    }
    final chats = await Future.wait([
      for (final id in ids)
        _request('Reading a Telegram chat', td.GetChat(chatId: id)),
    ]);
    return [
      if (!saved.hasProtectedContent)
        SourceChat(saved.id, 'Saved Messages', isSavedMessages: true),
      for (final chat in chats)
        if (chat.type is! td.ChatTypeSecret && !chat.hasProtectedContent)
          SourceChat(chat.id, chat.title),
    ];
  }

  Future<td.Chats> _recentChats() async {
    const list = td.GetChats(limit: _chatLimit);
    final cached = await _request('Listing Telegram chats', list);
    if (cached.chatIds.isNotEmpty) return cached;
    try {
      await _request(
        'Loading Telegram chats',
        const td.LoadChats(limit: _chatLimit),
      );
    } on TelegramFailure catch (error) {
      // TDLib returns 404 when the list is fully loaded, including when empty.
      if (error.code == 404) return cached;
      rethrow;
    }
    return _request('Listing Telegram chats', list);
  }

  Stream<List<Track>> index(int chatId) async* {
    int? oldestIndexedId;
    var cursor = 0;
    do {
      final page = await _request(
        'Searching Telegram audio',
        td.SearchChatMessages(
          chatId: chatId,
          query: '',
          fromMessageId: cursor,
          offset: 0,
          limit: 100,
          filter: const td.SearchMessagesFilterAudio(),
        ),
      );
      final next = page.nextFromMessageId;
      if (next < 0 || (next != 0 && cursor != 0 && next >= cursor)) {
        throw const TelegramFailure(
          'Telegram audio pagination did not advance.',
        );
      }
      final tracks = <Track>[];
      for (final message in page.messages) {
        final audio = _savableAudio(message);
        final oldest = oldestIndexedId;
        if (audio == null ||
            message.chatId != chatId ||
            message.id <= 0 ||
            (oldest != null && message.id >= oldest)) {
          continue;
        }
        // Results are newest first. An overlapping boundary needs only this
        // ID, not a collection that grows with the size of the chat history.
        oldestIndexedId = message.id;
        final title = audio.title.trim();
        final performer = audio.performer.trim();
        final local = audio.audio.local;
        // Indexing never downloads files. TDLib's complete cache can fill gaps
        // in server metadata, without treating its opaque cache name as a tag.
        final metadata = local.isDownloadingCompleted && local.path.isNotEmpty
            ? await readAudioMetadata(local.path, filenameFallback: false)
            : null;
        tracks.add(
          Track(
            chatId: chatId,
            messageId: message.id,
            title: title.isNotEmpty
                ? title
                : metadata?.title.isNotEmpty == true
                ? metadata!.title
                : audio.fileName.trim(),
            artist: performer.isNotEmpty ? performer : metadata?.artist ?? '',
            album: metadata?.album ?? '',
            duration: audio.duration > 0
                ? Duration(seconds: audio.duration)
                : metadata?.duration ?? Duration.zero,
          ),
        );
      }
      yield tracks;
      cursor = next;
    } while (cursor != 0);
  }

  Future<String> download(Track track) {
    _checkOpen();
    final key = (track.chatId, track.messageId);
    return _downloads.putIfAbsent(
      key,
      () => _locateAudio(track).whenComplete(() {
        _downloads.remove(key);
      }),
    );
  }

  Future<String> _locateAudio(Track track) async {
    final message = await _request(
      'Looking up the Telegram audio message',
      td.GetMessage(chatId: track.chatId, messageId: track.messageId),
    );
    final audio = _savableAudio(message);
    if (message.chatId != track.chatId ||
        message.id != track.messageId ||
        audio == null ||
        audio.audio.id <= 0) {
      throw const TelegramFailure(
        'This Telegram audio is no longer available to save.',
      );
    }
    final id = audio.audio.id;
    return _transfers.putIfAbsent(
      id,
      () => _download(id).whenComplete(() {
        _transfers.remove(id);
      }),
    );
  }

  // TDLib computes canBeSaved using both the message and chat protection flags.
  static td.Audio? _savableAudio(td.Message message) {
    final content = message.content;
    if (content is td.MessageAudio &&
        message.canBeSaved &&
        message.selfDestructType == null &&
        message.selfDestructIn == 0 &&
        message.autoDeleteIn == 0 &&
        message.ephemeralContent == null &&
        message.ephemeralMessageId == 0) {
      return content.audio;
    }
    return null;
  }

  Future<String> _download(int fileId) async {
    final td.File file;
    try {
      file = await _request(
        'Downloading Telegram audio',
        td.DownloadFile(
          fileId: fileId,
          priority: 32,
          offset: 0,
          limit: 0,
          synchronous: true,
        ),
        timeout: const Duration(minutes: 5),
      );
    } on TelegramFailure catch (failure) {
      if (failure._timedOut && !_shutdown.isCompleted) {
        await _cancelDownload(fileId);
      }
      rethrow;
    }
    final local = file.local;
    final localFile = File(local.path);
    if (!local.isDownloadingCompleted || !localFile.isAbsolute) {
      throw const TelegramFailure(
        'Telegram did not finish downloading the audio.',
      );
    }
    final FileStat stat;
    try {
      stat = await localFile.stat();
    } on FileSystemException {
      throw const TelegramFailure(
        'The downloaded Telegram audio is not accessible.',
      );
    }
    _checkOpen();
    if (stat.type != FileSystemEntityType.file) {
      throw const TelegramFailure(
        'The downloaded Telegram audio is not available locally.',
      );
    }
    if (file.size > 0 && stat.size != file.size) {
      throw const TelegramFailure(
        'The downloaded Telegram audio has an unexpected size.',
      );
    }
    return local.path;
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _shutdown.complete();
    try {
      await Future.wait(_transfers.keys.map(_cancelDownload).toList());
      await _transport.close().timeout(const Duration(seconds: 20));
    } on TelegramFailure {
      rethrow;
    } on td.TdException catch (error) {
      throw _nativeError('Closing Telegram', error.code);
    } catch (_) {
      throw const TelegramFailure('Could not close Telegram cleanly.');
    }
  }

  Future<void> _cancelDownload(int fileId) async {
    try {
      const timeout = Duration(seconds: 3);
      await _transport
          .invoke(
            td.CancelDownloadFile(fileId: fileId, onlyIfPending: false),
            timeout: timeout,
          )
          .timeout(timeout);
    } catch (_) {
      // Best effort: retain the original download failure, or proceed to
      // client shutdown, which also ends outstanding transfers.
    }
  }

  Future<R> _request<R extends td.TdObject>(
    String operation,
    td.TdFunction<R> request, {
    Duration? timeout,
    Set<String> retryOn = const <String>{},
  }) async {
    _checkOpen();
    final R result;
    try {
      result = await _transport.invoke(request, timeout: timeout);
    } on td.TdException catch (error) {
      throw _nativeError(
        operation,
        error.code,
        retryable: retryOn.contains(error.message),
        kind:
            request is td.SetTdlibParameters &&
                error.message == 'API_ID_INVALID'
            ? TelegramFailureKind.credentials
            : TelegramFailureKind.operation,
      );
    } on td.TdClientClosedException {
      throw _closedError;
    } on TimeoutException {
      throw TelegramFailure._('$operation timed out.', timedOut: true);
    } catch (_) {
      throw TelegramFailure('$operation failed.');
    }
    _checkOpen();
    return result;
  }

  void _checkOpen() {
    if (_shutdown.isCompleted) throw _closedError;
  }

  static TelegramFailure _nativeError(
    String operation,
    int code, {
    bool retryable = false,
    TelegramFailureKind kind = TelegramFailureKind.operation,
  }) => TelegramFailure._(
    '$operation failed (Telegram code $code).',
    code: code,
    retryable: retryable,
    kind: kind,
  );
}

final class _RuntimeTransport implements TelegramTransport {
  _RuntimeTransport(this._runtime, this._client);

  final td.TdRuntime _runtime;
  final td.TdClient _client;

  @override
  Stream<td.AuthorizationState> get authorizationStates =>
      _client.authorizationStates;

  @override
  Future<R> invoke<R extends td.TdObject>(
    td.TdFunction<R> request, {
    Duration? timeout,
  }) => _client.invoke(request, timeout: timeout);

  @override
  Future<void> close() async {
    await _runtime.close();
    if (!_client.isClosed) {
      throw const TelegramFailure(
        'Telegram did not finish closing its session.',
      );
    }
  }
}
