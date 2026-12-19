import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../local/local_library.dart';

final class LinuxWindowController extends ChangeNotifier {
  LinuxWindowController(this._local);

  static const _channel = MethodChannel('dev.sone.sone/desktop_window');
  final LocalLibraryController _local;
  int _revision = 0;
  bool _showRestartHint = false;

  bool get titleBarHidden => _local.titleBarHidden;
  bool get showRestartHint => _showRestartHint;

  Future<void> raise() async {
    await _channel.invokeMethod<bool>('raiseWindow');
  }

  /// Apply the saved choice before GTK maps the first Flutter frame.
  Future<void> restore() async {
    if (titleBarHidden) await _apply(true);
  }

  Future<void> setTitleBarHidden(bool hidden) async {
    if (hidden == titleBarHidden) return;
    _local.setTitleBarHidden(hidden);
    _showRestartHint = false;
    notifyListeners();
    await _apply(hidden);
  }

  Future<void> _apply(bool hidden) async {
    final revision = ++_revision;
    bool confirmed;
    try {
      confirmed =
          await _channel.invokeMethod<bool>('setTitleBarHidden', hidden) ??
          false;
    } on PlatformException {
      confirmed = false;
    } on MissingPluginException {
      confirmed = false;
    }
    if (revision != _revision || confirmed) return;
    _showRestartHint = true;
    notifyListeners();
  }

  @override
  void dispose() {
    _revision++;
    super.dispose();
  }
}
