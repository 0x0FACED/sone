import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'audio/media_kit_audio.dart';
import 'local/local_library.dart';
import 'platform/android_audio_focus.dart';
import 'platform/android_storage.dart';
import 'platform/audio_service_media.dart';
import 'platform/linux_audio_route.dart';
import 'platform/mpris.dart';
import 'platform/windows_media.dart';
import 'playback.dart';
import 'session/linux_session.dart';
import 'shell/workspace.dart';
import 'update/update_io.dart';

const _androidStorageChannel = MethodChannel('dev.sone.sone/android_storage');

Future<bool> launchNativeApp() async {
  final supported =
      Platform.isLinux ||
      Platform.isAndroid ||
      Platform.isWindows ||
      Platform.isMacOS;
  if (!supported) return false;

  final androidFocus = Platform.isAndroid ? AndroidAudioFocus() : null;
  final playback = PlaybackController(
    MediaKitAudioEngine(deferInitialization: !Platform.isAndroid),
    advanceOnEnd: true,
    focus: androidFocus,
  );
  final localLibrary = await LocalLibraryController.open(
    deleteSharedFiles: Platform.isAndroid ? requestAndroidAudioDeletion : null,
  );
  if (Platform.isAndroid) {
    unawaited(_requestAndroidAudioAndRescan(localLibrary));
  } else {
    unawaited(localLibrary.rescan(restoreRemoved: false));
  }

  final linux = Platform.isLinux;
  final android = Platform.isAndroid;
  final audioRoute = linux ? LinuxAudioRouteMonitor.start(playback) : null;
  runApp(
    SoneApp(
      playback: playback,
      localLibrary: localLibrary,
      session: linux ? LinuxMusicSession() : null,
      autoStartSession: linux && _hasSavedTelegramSession(),
      updates: createNativeUpdateController(),
      closeAudioRouteMonitor: audioRoute?.close,
      publishMediaControls: linux
          ? () async {
              final mpris = await MprisService.start(playback);
              return mpris.close;
            }
          : android
          ? () async {
              final media = await AndroidMediaService.start(
                playback,
                focus: androidFocus!,
                resolveArtwork: (track) =>
                    localLibrary.resolveTrackArtwork(track, priority: true),
                artworkNotifier: localLibrary,
              );
              return media.close;
            }
          : Platform.isMacOS
          ? () async {
              final media = await MacOSMediaService.start(
                playback,
                resolveArtwork: (track) =>
                    localLibrary.resolveTrackArtwork(track, priority: true),
                artworkNotifier: localLibrary,
              );
              return media.close;
            }
          : Platform.isWindows
          ? () async {
              final media = await WindowsMediaService.start(playback);
              return media.close;
            }
          : null,
    ),
  );
  return true;
}

Future<void> _requestAndroidAudioAndRescan(
  LocalLibraryController localLibrary,
) async {
  try {
    final granted = await _androidStorageChannel.invokeMethod<bool>(
      'requestAudioPermission',
    );
    if (granted == true && localLibrary.folders.isEmpty) {
      for (final folder in defaultSuggestedFolders()) {
        if (folder.label == 'Music' ||
            folder.label == 'Download' ||
            folder.label == 'Downloads') {
          await localLibrary.addFolder(folder.path, label: folder.label);
        }
      }
    }
  } on MissingPluginException {
    // Ignore when running outside Android activity host.
  }
  await localLibrary.rescan(restoreRemoved: false);
}

bool _hasSavedTelegramSession() {
  final env = Platform.environment;
  final xdg = env['XDG_DATA_HOME'];
  final home = env['HOME'];
  final base = xdg != null && xdg.startsWith('/')
      ? xdg
      : home != null && home.startsWith('/')
      ? '$home/.local/share'
      : null;
  if (base == null) return false;
  return Directory('$base/sone-spike/tdlib').existsSync();
}
