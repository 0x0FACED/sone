import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

/// audio_service eagerly opens its artwork cache even without artwork. Flutter
/// unit tests do not run the native sqflite plugin registrant. Keep that cache's
/// native database boundary headless; transport tests do not exercise SQL.
final class MediaCacheDatabase {
  MediaCacheDatabase(this.directory) {
    SqflitePlugin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, _handle);
    if (!Platform.isAndroid && !Platform.isIOS && !Platform.isMacOS) {
      _ready.complete();
    }
  }

  static const _channel = MethodChannel('com.tekartik.sqflite');
  final Directory directory;
  final _ready = Completer<void>();
  String? _path;

  Future<void> get ready => _ready.future;

  Future<Object?> _handle(MethodCall call) async {
    switch (call.method) {
      case 'getDatabasesPath':
        return directory.path;
      case 'openDatabase':
        final args = call.arguments as Map<Object?, Object?>;
        _path = args['path'] as String;
        return 1;
      case 'query':
        final args = call.arguments as Map<Object?, Object?>;
        if (args['sql'] != 'PRAGMA user_version') {
          throw StateError('Unexpected cache query ${args['sql']}');
        }
        if (!_ready.isCompleted) _ready.complete();
        return {
          'columns': ['user_version'],
          'rows': [
            [3],
          ],
        };
      case 'closeDatabase':
        return null;
      default:
        throw MissingPluginException('Unexpected cache SQL ${call.method}');
    }
  }

  Future<void> close() async {
    await ready;
    final path = _path;
    if (path != null) {
      // Reusing the public single-instance handle also waits for the original
      // cache open to finish (the native version query is not the final step).
      final database = await openDatabase(path);
      await database.close();
    }
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  }
}
