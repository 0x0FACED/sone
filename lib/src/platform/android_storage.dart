import 'dart:io';

import 'package:flutter/services.dart';

const _androidStorage = MethodChannel('dev.sone.sone/android_storage');

/// Requests system-approved deletion of indexed shared audio on Android.
///
/// Only confirmed deleted input paths are returned. Cancellation, unavailable
/// authorization and unindexed files remain the caller's responsibility.
Future<Set<String>> requestAndroidAudioDeletion(Set<String> paths) async {
  if (!Platform.isAndroid || paths.isEmpty) return <String>{};
  try {
    final deleted = await _androidStorage.invokeListMethod<String>(
      'requestAudioDeletion',
      paths.toList(growable: false),
    );
    return deleted?.where(paths.contains).toSet() ?? <String>{};
  } on PlatformException {
    return <String>{};
  } on MissingPluginException {
    return <String>{};
  }
}

/// Opens Android's system share sheet for an existing local audio file.
Future<bool> shareAndroidAudioFile({
  required String path,
  String? title,
  String? artist,
}) async {
  if (!Platform.isAndroid || path.isEmpty) return false;
  try {
    final shared = await _androidStorage.invokeMethod<bool>('shareAudioFile', {
      'path': path,
      'title': title,
      'artist': artist,
    });
    return shared == true;
  } on PlatformException {
    return false;
  } on MissingPluginException {
    return false;
  }
}
