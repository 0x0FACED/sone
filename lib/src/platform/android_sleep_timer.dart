import 'dart:io';

import 'package:flutter/services.dart';

/// Platform notification bridge for the sleep timer (Android-only in production).
abstract interface class SleepTimerNotifier {
  Future<void> showCountdown({
    required DateTime deadline,
    required String title,
    required String body,
    required String cancelLabel,
  });

  Future<void> showEndOfTrack({
    required String title,
    required String body,
    required String cancelLabel,
  });

  Future<void> cancel();

  void setHandlers({
    VoidCallback? onCancelRequested,
    VoidCallback? onOpenPlayerRequested,
  });

  void dispose();
}

/// Bridges [ShellController]'s sleep timer with Android's system notification.
final class AndroidSleepTimerNotifier implements SleepTimerNotifier {
  AndroidSleepTimerNotifier({
    MethodChannel channel = const MethodChannel('dev.sone.sone/sleep_timer'),
  }) : _channel = channel;

  final MethodChannel _channel;
  VoidCallback? _onCancelRequested;
  VoidCallback? _onOpenPlayerRequested;
  bool _disposed = false;

  @override
  void setHandlers({
    VoidCallback? onCancelRequested,
    VoidCallback? onOpenPlayerRequested,
  }) {
    if (_disposed) return;
    _onCancelRequested = onCancelRequested;
    _onOpenPlayerRequested = onOpenPlayerRequested;
    if (onCancelRequested == null && onOpenPlayerRequested == null) {
      _channel.setMethodCallHandler(null);
      return;
    }
    _channel.setMethodCallHandler(_handleMethodCall);
    if (onOpenPlayerRequested != null) {
      _consumePendingOpen();
    }
  }

  Future<void> _consumePendingOpen() async {
    if (_disposed || !Platform.isAndroid) return;
    try {
      final pending = await _channel.invokeMethod<bool>(
        'consumePendingOpenPlayer',
      );
      if (pending == true && !_disposed) {
        _onOpenPlayerRequested?.call();
      }
    } on PlatformException {
      // Notification bridge is best-effort.
    } on MissingPluginException {
      // Ignore in tests or unsupported runners.
    }
  }

  Future<Object?> _handleMethodCall(MethodCall call) async {
    if (_disposed) return null;
    switch (call.method) {
      case 'cancelSleepTimer':
        _onCancelRequested?.call();
      case 'openPlayer':
        _onOpenPlayerRequested?.call();
    }
    return null;
  }

  @override
  Future<void> showCountdown({
    required DateTime deadline,
    required String title,
    required String body,
    required String cancelLabel,
  }) => _invoke('showCountdown', {
    'deadlineEpochMs': deadline.millisecondsSinceEpoch,
    'title': title,
    'body': body,
    'cancelLabel': cancelLabel,
  });

  @override
  Future<void> showEndOfTrack({
    required String title,
    required String body,
    required String cancelLabel,
  }) => _invoke('showEndOfTrack', {
    'title': title,
    'body': body,
    'cancelLabel': cancelLabel,
  });

  @override
  Future<void> cancel() => _invoke('cancel');

  Future<void> _invoke(String method, [Map<String, Object?>? arguments]) async {
    if (_disposed || !Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } on PlatformException {
      // Notification updates are best-effort.
    } on MissingPluginException {
      // Ignore in tests or unsupported runners.
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _onCancelRequested = null;
    _onOpenPlayerRequested = null;
    if (Platform.isAndroid) {
      _channel.setMethodCallHandler(null);
    }
  }
}
