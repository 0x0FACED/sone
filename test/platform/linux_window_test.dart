import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/local/local_library.dart';
import 'package:sone/src/platform/linux_window.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('dev.sone.sone/desktop_window');
  late Directory dir;
  LocalLibraryController open() => LocalLibraryController.openSync(
    databasePath: '${dir.path}/local.sqlite',
    defaultFolders: const [],
  );

  setUp(() {
    dir = Directory.systemTemp.createTempSync('sone_window_');
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    dir.deleteSync(recursive: true);
  });

  test('unconfirmed live change is still applied at next startup', () async {
    messenger.setMockMethodCallHandler(channel, (_) async => false);
    final local = open();
    final window = LinuxWindowController(local);
    await window.setTitleBarHidden(true);
    expect(window.showRestartHint, isTrue);
    window.dispose();
    await local.close();

    var visible = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'setTitleBarHidden') throw MissingPluginException();
      visible = !(call.arguments as bool);
      return true;
    });
    final reopened = open();
    addTearDown(reopened.close);
    final restored = LinuxWindowController(reopened);
    addTearDown(restored.dispose);
    await restored.restore();
    expect(visible, isFalse);
    expect(restored.showRestartHint, isFalse);
  });

  test('a late failure cannot undo a newer title bar choice', () async {
    final first = Completer<bool>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.arguments == true) return first.future;
      return true;
    });
    final local = open();
    addTearDown(local.close);
    final window = LinuxWindowController(local);
    addTearDown(window.dispose);
    final hiding = window.setTitleBarHidden(true);
    await window.setTitleBarHidden(false);
    first.complete(false);
    await hiding;
    expect(window.showRestartHint, isFalse);
    expect(window.titleBarHidden, isFalse);
    final reopened = open();
    addTearDown(reopened.close);
    expect(reopened.titleBarHidden, isFalse);
  });
}
