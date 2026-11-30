import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'src/audio/media_kit_audio.dart';
import 'src/catalog.dart';
import 'src/library.dart';
import 'src/platform/mpris.dart';
import 'src/platform/profile.dart';
import 'src/playback.dart';
import 'src/session/session.dart';
import 'src/telegram/telegram.dart';

Future<void> main(List<String> args) async {
  if (!Platform.isLinux) {
    stderr.writeln('Этот срез Sone запускается только на Linux.');
    exit(1);
  }
  final terminal = _Terminal();
  ProcessSignal? interrupted;
  void Function()? interruptSession;
  void interrupt(ProcessSignal signal) {
    interrupted ??= signal;
    unawaited(terminal.close());
    interruptSession?.call();
  }

  final signals = [
    ProcessSignal.sigint.watch().listen(interrupt),
    ProcessSignal.sigterm.watch().listen(interrupt),
  ];
  var code = 0;
  try {
    if (args.isEmpty || args.length == 1 && args.single == '--configure') {
      if (!stdin.hasTerminal) {
        throw const _CliFailure('Для входа нужен интерактивный терминал.');
      }
      await _telegram(
        terminal,
        configureOnly: args.isNotEmpty,
        setInterrupt: (callback) => interruptSession = callback,
      );
    } else if (args.length == 1 && args.single == '--check-tdlib') {
      stdout.writeln('TDLib ${await TelegramClient.nativeVersion()}');
    } else if (args.length >= 2 && args.first == '--local') {
      await _local(terminal, args.skip(1));
    } else if (args.length == 1 && args.single == '--help') {
      _usage();
    } else {
      _usage();
      code = 2;
    }
  } on _InputEnded {
    // EOF or interruption at an interactive prompt.
  } catch (error) {
    _reportFailure(error);
    code = 1;
  } finally {
    await terminal.close();
    for (final signal in signals) {
      await signal.cancel();
    }
  }
  await stdout.flush();
  await stderr.flush();
  // The Flutter Linux runner can outlive an entrypoint that renders no frame.
  exit(interrupted == null ? code : 128 + interrupted!.signalNumber);
}

void _usage() => stdout.writeln('''
Sone — терминальный Linux-срез.
  sone                   войти в Telegram и выбрать один чат
  sone --configure       заменить API ID/hash, сохранив ключ профиля
  sone --check-tdlib     проверить загрузку TDLib, без входа
  sone --local FILE ...  воспроизвести локальные файлы без Telegram''');

Future<void> _telegram(
  _Terminal terminal, {
  required bool configureOnly,
  required void Function(void Function()?) setInterrupt,
}) async {
  final profile = await Profile.open();
  final cancelled = Completer<void>();
  setInterrupt(() {
    if (!cancelled.isCompleted) cancelled.complete();
  });
  try {
    final credentials = await profile.credentials(
      terminal.authInput,
      replace: configureOnly,
      cancelled: cancelled.future,
    );
    if (configureOnly) {
      stdout.writeln('API-данные сохранены в системной связке ключей.');
      return;
    }
    if (terminal.closed) return;
    final telegram = await TelegramClient.open(
      databaseDirectory: profile.databaseDirectory,
      filesDirectory: profile.filesDirectory,
      apiId: credentials.apiId,
      apiHash: credentials.apiHash,
      databaseKey: credentials.databaseKey,
    );
    setInterrupt(() {
      // Close cancels in-flight requests; the finally below owns its result.
      unawaited(telegram.close().catchError((Object _) {}));
    });
    try {
      if (terminal.closed) return;
      await telegram.authorize(
        (prompt) async => SubmitAuthValue(await terminal.authInput(prompt)),
      );
      final accountId = await telegram.accountId();
      stdout.writeln('Telegram: вход выполнен.');
      final catalog = Catalog.open(profile.catalogPath);
      try {
        final library = _ChatLibrary(telegram, catalog, accountId);
        await _withPlayer((playback) async {
          if (library.chat == null) {
            try {
              await library.choose(terminal);
            } on TelegramFailure catch (error) {
              _reportFailure(error);
            }
          } else {
            library.show();
          }
          _commands(telegram: true);
          await _commandLoop(terminal, playback, library: library);
        });
      } finally {
        catalog.close();
      }
    } finally {
      await telegram.close();
    }
  } finally {
    setInterrupt(null);
    await profile.close();
  }
}

Future<void> _local(_Terminal terminal, Iterable<String> paths) async {
  final queue = <PlayableTrack>[];
  for (final given in paths) {
    if (await FileSystemEntity.type(given) != FileSystemEntityType.file) {
      throw const _CliFailure(
        'Каждый аргумент --local должен указывать на обычный файл.',
      );
    }
    final path = await File(given).resolveSymbolicLinks();
    final track = Track(
      chatId: 0,
      messageId: queue.length + 1,
      title: File(path).uri.pathSegments.last,
      artist: '',
      duration: Duration.zero,
    );
    queue.add(PlayableTrack(track, () async => path));
  }
  await _withPlayer((playback) async {
    await playback.setQueue(queue);
    _showPlayback(playback.state);
    _commands(telegram: false);
    await _commandLoop(terminal, playback);
  });
}

Future<void> _withPlayer(Future<void> Function(PlaybackController) run) async {
  final PlaybackController playback;
  try {
    playback = PlaybackController(MediaKitAudioEngine());
  } catch (_) {
    throw const _CliFailure(
      'Не удалось загрузить libmpv. Установи системный libmpv.so.2 (на Arch пакет mpv).',
    );
  }
  try {
    final MprisService mpris;
    try {
      mpris = await MprisService.start(playback);
    } catch (_) {
      throw const _CliFailure(
        'Не удалось зарегистрировать org.mpris.MediaPlayer2.sone. Проверь desktop D-Bus и не запущен ли уже Sone.',
      );
    }
    try {
      await run(playback);
    } finally {
      await mpris.close();
    }
  } finally {
    await playback.dispose();
  }
}

final class _ChatLibrary {
  _ChatLibrary(this.telegram, this.catalog, this.accountId)
    : chat = catalog.selectedChat(accountId);

  static const _trackLimit = 100;
  static const _chatLimit = 50;
  final TelegramClient telegram;
  final Catalog catalog;
  final int accountId;
  SourceChat? chat;
  List<Track> _listed = const [];

  Future<void> choose(_Terminal terminal) async {
    while (true) {
      final query = await terminal.read(
        'Поиск чата по названию (Enter: недавние, :q: назад): ',
      );
      if (query == null || query == ':q') return;
      final chats = (await telegram.chats(
        query: query,
      )).take(_chatLimit).toList();
      if (chats.isEmpty) {
        stdout.writeln('Ничего не найдено. Уточни название.');
        continue;
      }
      for (var i = 0; i < chats.length; i++) {
        stdout.writeln('${i + 1}. ${_chatLabel(chats[i])}');
      }
      final input = await terminal.read(
        'Номер чата (Enter: повторить поиск): ',
      );
      if (input == null) return;
      if (input.isEmpty) continue;
      final number = int.tryParse(input);
      if (number == null || number < 1 || number > chats.length) {
        stdout.writeln('Нет чата с таким номером.');
        continue;
      }
      final selected = chats[number - 1];
      catalog.selectChat(accountId, selected);
      chat = selected;
      show();
      await sync(terminal);
      return;
    }
  }

  Future<void> sync(_Terminal terminal) async {
    final selected = chat;
    if (selected == null) {
      throw const _CliFailure('Сначала выбери чат командой chat.');
    }
    var pages = 0;
    var count = 0;
    try {
      await for (final tracks in telegram.index(selected.id)) {
        if (terminal.closed) return;
        catalog.savePage(accountId, tracks);
        pages++;
        count += tracks.length;
        stdout.writeln('Страниц: $pages; аудиосообщений получено: $count.');
      }
    } catch (_) {
      // The next command can use pages saved before the request failed.
      show();
      rethrow;
    }
    stdout.writeln('Индексирование завершено.');
    show();
  }

  void show() {
    final selected = chat;
    if (selected == null) {
      _listed = const [];
      stdout.writeln('Чат не выбран.');
      return;
    }
    _listed = catalog.tracks(accountId, selected.id, limit: _trackLimit);
    stdout.writeln(
      '${_chatLabel(selected)} — локальный каталог (до $_trackLimit новых треков)',
    );
    if (_listed.isEmpty) stdout.writeln('Аудиосообщений пока нет.');
    for (var i = 0; i < _listed.length; i++) {
      stdout.writeln('${i + 1}. ${_trackLabel(_listed[i])}');
    }
  }

  Future<void> play(PlaybackController playback, String index) async {
    final number = int.tryParse(index);
    if (number == null || number < 1 || number > _listed.length) {
      throw const _CliFailure('Нет трека с таким номером. Список: tracks.');
    }
    final queue = [
      for (final track in _listed)
        PlayableTrack(track, () async {
          try {
            return await telegram.download(track);
          } on TelegramFailure catch (error) {
            throw PlaybackException(error.message);
          }
        }),
    ];
    await playback.setQueue(queue, index: number - 1);
  }
}

void _commands({required bool telegram}) {
  stdout.writeln(
    'Команды: ${telegram ? 'chat, sync, tracks, play N, ' : ''}'
    'play, pause, next, prev, seek СЕКУНДЫ, stop, status, help, quit.',
  );
}

Future<void> _commandLoop(
  _Terminal terminal,
  PlaybackController playback, {
  _ChatLibrary? library,
}) async {
  while (true) {
    final input = await terminal.read('sone> ');
    if (input == null || input == 'quit') return;
    if (input.isEmpty) continue;
    final words = input.split(RegExp(r'\s+'));
    try {
      switch (words) {
        case ['chat'] when library != null:
          await library.choose(terminal);
        case ['sync'] when library != null:
          await library.sync(terminal);
        case ['tracks'] when library != null:
          library.show();
        case ['play', final index] when library != null:
          await library.play(playback, index);
          _showPlayback(playback.state);
        case ['play']:
          await playback.play();
        case ['pause']:
          await playback.pause();
        case ['next']:
          await playback.next();
          _showPlayback(playback.state);
        case ['prev']:
          await playback.previous();
          _showPlayback(playback.state);
        case ['seek', final value]:
          final seconds = double.tryParse(value);
          if (seconds == null ||
              !seconds.isFinite ||
              seconds < 0 ||
              seconds > 1e9) {
            throw const _CliFailure(
              'Укажи позицию в секундах, например seek 12.5.',
            );
          }
          await playback.seek(
            Duration(microseconds: (seconds * 1000000).round()),
          );
        case ['stop']:
          await playback.stop();
        case ['status']:
          _showPlayback(playback.state);
        case ['help']:
          _commands(telegram: library != null);
        default:
          stdout.writeln('Неизвестная команда. Подсказка: help.');
      }
    } catch (error) {
      _reportFailure(error);
    }
  }
}

void _showPlayback(PlaybackSnapshot state) {
  final track = state.track;
  final position = (state.position.inMilliseconds / 1000).toStringAsFixed(1);
  final duration = (state.duration.inMilliseconds / 1000).toStringAsFixed(1);
  stdout.writeln(
    '${state.status.name} $position/$duration с — ${track == null ? 'без трека' : _trackLabel(track)}',
  );
  final error = state.error;
  if (error != null) _reportFailure(error);
}

String _chatLabel(SourceChat chat) =>
    chat.isSavedMessages ? 'Избранное Telegram' : _visible(chat.title);

String _trackLabel(Track track) => _visible(
  '${track.title.isEmpty ? 'Без названия' : track.title}${track.artist.isEmpty ? '' : ' — ${track.artist}'}',
);

final _controlCharacters = RegExp(
  r'[\x00-\x1f\x7f-\x9f\u200e\u200f\u202a-\u202e\u2066-\u2069]',
);
String _visible(String label) => label.replaceAll(_controlCharacters, ' ');

void _reportFailure(Object error) {
  final message = switch (error) {
    _CliFailure(:final message) => message,
    ProfileFailure(:final message) => message,
    TelegramFailure(:final message) => message,
    PlaybackException() => error.toString(),
    _ => 'Не удалось выполнить операцию (${error.runtimeType}).',
  };
  stderr.writeln(_visible(message));
}

final class _CliFailure implements Exception {
  const _CliFailure(this.message);
  final String message;
}

final class _InputEnded implements Exception {}

final class _Terminal {
  final _lines = StreamIterator(
    stdin
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter()),
  );
  bool? _previousEcho;
  Future<void>? _closed;
  bool get closed => _closed != null;

  Future<String?> read(String prompt) async {
    if (_closed != null) return null;
    stdout.write(prompt);
    await stdout.flush();
    return await _lines.moveNext() ? _lines.current.trim() : null;
  }

  Future<String> authInput(AuthPrompt prompt) async {
    final label = switch (prompt.input) {
      AuthInput.apiId => 'Telegram API ID',
      AuthInput.apiHash => 'Telegram API hash',
      AuthInput.phone => 'Номер телефона Telegram (в международном формате)',
      AuthInput.code => 'Код входа Telegram',
      AuthInput.password => 'Пароль двухэтапной аутентификации Telegram',
      AuthInput.email => 'Адрес электронной почты Telegram',
      AuthInput.emailCode => 'Код подтверждения электронной почты Telegram',
    };
    if (prompt.rejected) {
      final code = prompt.errorCode;
      stdout.writeln(
        code == null ? 'Проверь введённые данные.' : 'Telegram: ошибка $code.',
      );
    }
    return secret('$label: ');
  }

  Future<String> secret(String prompt) async {
    if (_closed != null) throw _InputEnded();
    if (!stdin.hasTerminal) {
      throw const _CliFailure('Секрет нельзя вводить из файла или pipe.');
    }
    _previousEcho = stdin.echoMode;
    stdin.echoMode = false;
    try {
      if (_closed != null) throw _InputEnded();
      stdout.write(prompt);
      await stdout.flush();
      if (!await _lines.moveNext()) throw _InputEnded();
      // Do not trim a Telegram 2FA password; spaces can be intentional.
      return _lines.current;
    } finally {
      _restoreEcho();
    }
  }

  void _restoreEcho() {
    final echo = _previousEcho;
    if (echo == null) return;
    stdin.echoMode = echo;
    _previousEcho = null;
    stdout.writeln();
  }

  Future<void> close() {
    _restoreEcho();
    return _closed ??= _lines.cancel();
  }
}
