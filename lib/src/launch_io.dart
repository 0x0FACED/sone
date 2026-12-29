import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'audio/media_kit_audio.dart';
import 'discovery/hybrid_discovery.dart';
import 'discovery/youtube_explode_discovery.dart';
import 'discovery/yt_dlp_discovery.dart';
import 'local/local_library.dart';
import 'network_proxy.dart';
import 'platform/android_audio_focus.dart';
import 'platform/android_sleep_timer.dart';
import 'platform/android_storage.dart';
import 'platform/audio_service_media.dart';
import 'platform/desktop_audio_focus.dart';
import 'platform/desktop_share.dart';
import 'platform/linux_audio_route.dart';
import 'platform/linux_window.dart';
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
  final desktopFocus = Platform.isAndroid
      ? null
      : DesktopAudioFocus(
          activity: Platform.isLinux
              ? null
              : const EventChannel(
                  'dev.sone.sone/audio_ducking',
                ).receiveBroadcastStream().cast<bool>(),
        );
  final playback = PlaybackController(
    MediaKitAudioEngine(deferInitialization: !Platform.isAndroid),
    advanceOnEnd: true,
    focus: androidFocus ?? desktopFocus,
  );
  final localLibrary = await LocalLibraryController.open(
    deleteSharedFiles: Platform.isAndroid ? requestAndroidAudioDeletion : null,
  );
  var activeProxy = localLibrary.networkProxyPrefs;
  HttpOverrides.global = _SoneProxyHttpOverrides(() => activeProxy);
  if (Platform.isAndroid) {
    unawaited(_requestAndroidAudioAndRescan(localLibrary));
  } else {
    unawaited(localLibrary.rescan(restoreRemoved: false));
  }

  final linux = Platform.isLinux;
  final android = Platform.isAndroid;
  final window = linux ? LinuxWindowController(localLibrary) : null;
  await window?.restore();
  final audioRoute = linux
      ? LinuxAudioRouteMonitor.start(playback, onDucking: desktopFocus!.update)
      : null;
  final youtube = YoutubeExplodeDiscoveryClient();
  runApp(
    SoneApp(
      playback: playback,
      localLibrary: localLibrary,
      linuxWindow: window,
      session: linux ? LinuxMusicSession() : null,
      autoStartSession: linux && _hasSavedTelegramSession(),
      updates: await createNativeUpdateController(),
      discoveryClient: android
          ? youtube
          : HybridDiscoveryClient(
              youtube: youtube,
              ytDlp: YtDlpDiscoveryClient(),
            ),
      onNetworkProxyChanged: (next) => activeProxy = next,
      onShareFile: android
          ? (path, {title, artist, forceCleanCopy = false}) =>
                shareAndroidAudioFile(path: path, title: title, artist: artist)
          : (path, {title, artist, forceCleanCopy = false}) =>
                copyFileToDesktopClipboard(
                  path,
                  title: title,
                  artist: artist,
                  forceCleanCopy: forceCleanCopy,
                ),
      closeAudioRouteMonitor: audioRoute?.close,
      sleepTimerNotifier: android ? AndroidSleepTimerNotifier() : null,
      publishMediaControls: window != null
          ? () async {
              final mpris = await MprisService.start(
                playback,
                onRaise: window.raise,
                resolveArtwork: (track) =>
                    localLibrary.resolveTrackArtwork(track, priority: true),
              );
              var lastArtworkRevision = localLibrary.artworkRevision;
              void onArtworkChanged() {
                final nextRevision = localLibrary.artworkRevision;
                if (nextRevision == lastArtworkRevision) return;
                lastArtworkRevision = nextRevision;
                mpris.refreshArtwork();
              }

              localLibrary.addListener(onArtworkChanged);
              return () async {
                localLibrary.removeListener(onArtworkChanged);
                await mpris.close();
              };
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

final class _SoneProxyHttpOverrides extends HttpOverrides {
  _SoneProxyHttpOverrides(this._currentProxy);

  final NetworkProxyPrefs Function() _currentProxy;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    return client
      ..findProxy = ((uri) {
        final prefs = _currentProxy();
        if (prefs.enabled &&
            prefs.isValid &&
            prefs.type == NetworkProxyType.http) {
          return 'PROXY ${prefs.trimmedHost}:${prefs.port}';
        }
        return HttpClient.findProxyFromEnvironment(uri);
      })
      ..authenticateProxy = ((host, port, scheme, realm) async {
        final prefs = _currentProxy();
        if (prefs.enabled &&
            prefs.isValid &&
            prefs.type == NetworkProxyType.http &&
            prefs.hasCredentials &&
            host == prefs.trimmedHost &&
            port == prefs.port) {
          client.addProxyCredentials(
            host,
            port,
            realm ?? '',
            HttpClientBasicCredentials(prefs.username, prefs.password),
          );
          return true;
        }
        return false;
      });
  }
}
