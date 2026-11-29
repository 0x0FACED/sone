import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../session/session.dart';

final class ProfileFailure implements Exception {
  const ProfileFailure(this.message);
  final String message;
}

final class TelegramCredentials {
  const TelegramCredentials(this.apiId, this.apiHash, this.databaseKey);
  final int apiId;
  final String apiHash;
  final String databaseKey;
}

/// Single-writer TDLib profile; the key is never written beside the database.
abstract interface class Profile {
  static Future<Profile> open() => _Profile.open();

  String get databaseDirectory;
  String get filesDirectory;
  String get catalogPath;

  Future<TelegramCredentials> credentials(
    ReadAuthInput readInput, {
    bool replace = false,
    Future<void>? cancelled,
  });

  Future<void> close();
}

final class _Profile implements Profile {
  _Profile(this._path, this._lock);

  // POSIX file locks exclude other processes, not another file descriptor in
  // this process. Keep one reservation until the OS lock has been released.
  static bool _reserved = false;
  final String _path;
  final RandomAccessFile _lock;
  Future<void>? _closing;

  @override
  String get databaseDirectory => '$_path/tdlib';
  @override
  String get filesDirectory => '$_path/media';
  @override
  String get catalogPath => '$_path/catalog.sqlite';

  static Future<Profile> open() async {
    if (_reserved) {
      throw const ProfileFailure('Профиль уже открыт в этом процессе.');
    }
    _reserved = true;
    try {
      return await _open();
    } catch (_) {
      _reserved = false;
      rethrow;
    }
  }

  static Future<_Profile> _open() async {
    final env = Platform.environment;
    final xdg = env['XDG_DATA_HOME'];
    final home = env['HOME'];
    final data = xdg != null && xdg.startsWith('/')
        ? xdg
        : home != null && home.startsWith('/')
        ? '$home/.local/share'
        : throw const ProfileFailure(
            'Не найден абсолютный путь к домашнему каталогу.',
          );
    await Directory(data).create(recursive: true);
    final dir = Directory('$data/sone-spike');
    if (await FileSystemEntity.type(dir.path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      await _runProcess('mkdir', ['-m', '700', '--', dir.path]);
    }
    final type = await FileSystemEntity.type(dir.path, followLinks: false);
    if (type != FileSystemEntityType.directory ||
        (await dir.stat()).mode & 0x1ff != 0x1c0) {
      throw const ProfileFailure(
        'Каталог sone-spike должен быть обычным каталогом с правами 0700.',
      );
    }
    final canonical = await dir.resolveSymbolicLinks();
    final lock = await File(
      '$canonical/profile.lock',
    ).open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.exclusive);
    } on FileSystemException {
      await lock.close();
      throw const ProfileFailure(
        'Профиль занят другой копией Sone или не поддерживает блокировку.',
      );
    }
    return _Profile(canonical, lock);
  }

  @override
  Future<TelegramCredentials> credentials(
    ReadAuthInput readInput, {
    bool replace = false,
    Future<void>? cancelled,
  }) async {
    final saved = await _lookup(cancelled);
    if (saved != null && !replace) return saved;
    if (saved == null &&
        (await Directory(databaseDirectory).exists() ||
            await Directory(filesDirectory).exists())) {
      throw const ProfileFailure(
        'Ключ существующего Telegram-профиля не найден. Разблокируй или восстанови системную связку ключей.',
      );
    }

    var rejected = false;
    late final int apiId;
    while (true) {
      final value = await readInput((
        input: AuthInput.apiId,
        rejected: rejected,
        errorCode: null,
      ));
      final parsed = int.tryParse(value.trim(), radix: 10);
      if (parsed != null && parsed > 0 && parsed <= 0x7fffffff) {
        apiId = parsed;
        break;
      }
      rejected = true;
    }
    rejected = false;
    late final String apiHash;
    while (true) {
      final value = (await readInput((
        input: AuthInput.apiHash,
        rejected: rejected,
        errorCode: null,
      ))).trim();
      if (_hashPattern.hasMatch(value)) {
        apiHash = value;
        break;
      }
      rejected = true;
    }

    final key = saved?.databaseKey ?? _generateKey();
    final credentials = TelegramCredentials(apiId, apiHash, key);
    await _store(credentials, cancelled);
    return credentials;
  }

  static final _hashPattern = RegExp(r'^[a-fA-F0-9]{32}$');

  static String _generateKey() {
    final random = Random.secure();
    return base64Encode(List.generate(32, (_) => random.nextInt(256)));
  }

  List<String> get _attributes => [
    'application',
    'dev.sone.sone',
    'profile',
    _path,
  ];

  Future<TelegramCredentials?> _lookup(Future<void>? cancelled) async {
    final ({int exitCode, String stdout, String stderr}) result;
    try {
      result = await _runProcess(
        'secret-tool',
        ['lookup', ..._attributes],
        cancelled: cancelled,
        captureOutput: true,
      );
    } on ProcessException {
      throw const ProfileFailure(
        'Установи secret-tool (libsecret) и запусти приложение в сеансе desktop D-Bus.',
      );
    }
    final output = result.stdout;
    if (result.exitCode == 1 && output.isEmpty && result.stderr.isEmpty) {
      return null;
    }
    if (result.exitCode != 0) {
      throw const ProfileFailure(
        'Не удалось прочитать системную связку ключей. Разблокируй её и повтори.',
      );
    }
    try {
      final data = jsonDecode(output);
      if (data
          case {
            'apiId': final int id,
            'apiHash': final String hash,
            'databaseKey': final String key,
          }
          when id > 0 &&
              id <= 0x7fffffff &&
              _hashPattern.hasMatch(hash) &&
              base64Decode(key).length == 32) {
        return TelegramCredentials(id, hash, key);
      }
    } on FormatException {
      // Never report FormatException.source: it contains the keyring payload.
    }
    throw const ProfileFailure(
      'Запись Sone в системной связке ключей повреждена.',
    );
  }

  Future<void> _store(
    TelegramCredentials value,
    Future<void>? cancelled,
  ) async {
    try {
      final result = await _runProcess(
        'secret-tool',
        ['store', '--label=Sone Telegram spike', ..._attributes],
        cancelled: cancelled,
        input: jsonEncode({
          'apiId': value.apiId,
          'apiHash': value.apiHash,
          'databaseKey': value.databaseKey,
        }),
      );
      if (result.exitCode == 0) return;
    } on IOException {
      // No raw details from the credential process.
    }
    throw const ProfileFailure(
      'Не удалось сохранить Telegram-ключи в системной связке ключей.',
    );
  }

  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    await _lock.close();
    _reserved = false;
  }
}

Future<({int exitCode, String stdout, String stderr})> _runProcess(
  String executable,
  List<String> arguments, {
  Future<void>? cancelled,
  bool captureOutput = false,
  String? input,
}) async {
  const timeout = Duration(seconds: 20);
  var wasCancelled = false;
  cancelled?.then((_) => wasCancelled = true).ignore();
  final starting = Process.start(executable, arguments);
  final child = await starting.timeout(
    timeout,
    onTimeout: () {
      starting.then((lateChild) {
        lateChild.kill(ProcessSignal.sigkill);
        lateChild.stdin.close().ignore();
        lateChild.stdout.drain<void>().ignore();
        lateChild.stderr.drain<void>().ignore();
      }).ignore();
      throw const ProfileFailure('Не удалось запустить системную команду.');
    },
  );

  Future<String> output(Stream<List<int>> stream) => captureOutput
      ? const Utf8Decoder(allowMalformed: true).bind(stream).join()
      : stream.drain<void>().then((_) => '');

  Future<void> writeInput() async {
    if (wasCancelled) {
      throw const ProfileFailure('Операция отменена.');
    }
    if (input != null) child.stdin.write(input);
    await child.stdin.close();
  }

  final done = Future.wait<Object?>([
    child.exitCode,
    output(child.stdout),
    output(child.stderr),
    writeInput().then<Object?>((_) => null),
  ], eagerError: true);
  try {
    final values =
        await Future.any([
          done,
          if (cancelled != null)
            cancelled.then<List<Object?>>(
              (_) => throw const ProfileFailure('Операция отменена.'),
            ),
        ]).timeout(
          timeout,
          onTimeout: () =>
              throw const ProfileFailure('Системная команда не отвечает.'),
        );
    return (
      exitCode: values[0] as int,
      stdout: values[1] as String,
      stderr: values[2] as String,
    );
  } catch (_) {
    child.kill(ProcessSignal.sigkill);
    await child.exitCode.timeout(
      const Duration(seconds: 2),
      onTimeout: () => -1,
    );
    rethrow;
  }
}
