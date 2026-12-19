import 'package:flutter/foundation.dart';

import 'github_release.dart';

enum UpdateStatus {
  idle,
  checking,
  noRelease,
  upToDate,
  available,
  downloading,
  ready,
  installing,
  checkFailed,
}

enum AndroidInstallResult { opened, permissionNeeded }

typedef AndroidUpdates = ({
  Future<String> Function(AndroidReleaseAsset, ValueChanged<int>) download,
  Future<AndroidInstallResult> Function(String path, String version) install,
});

final class UpdateController extends ChangeNotifier {
  UpdateController({
    required Future<String> Function() installedVersion,
    required Future<GitHubRelease?> Function() latestRelease,
    required Future<bool> Function(Uri) openReleasePage,
    AndroidUpdates? android,
    VoidCallback? close,
    this.previewBuild = false,
  }) : _readInstalledVersion = installedVersion,
       _latestRelease = latestRelease,
       _openReleasePage = openReleasePage,
       _android = android,
       _close = close;

  final Future<String> Function() _readInstalledVersion;
  final Future<GitHubRelease?> Function() _latestRelease;
  final Future<bool> Function(Uri) _openReleasePage;
  final AndroidUpdates? _android;
  final VoidCallback? _close;

  /// Side-by-side preview builds use a different application ID/signature and
  /// cannot install the production APK in-app.
  final bool previewBuild;
  String? _installedVersion;
  GitHubRelease? _release;
  String? _apkPath;
  UpdateStatus _status = UpdateStatus.idle;
  UpdateProblem? _problem;
  int _percentage = 0;
  int _receivedBytes = 0;
  int _lastNotifiedBytes = 0;
  bool _disposed = false;

  String? get installedVersion => _installedVersion;
  GitHubRelease? get release => _release;
  UpdateStatus get status => _status;
  UpdateProblem? get problem => _problem;
  int get percentage => _percentage;
  int get receivedBytes => _receivedBytes;
  int? get totalBytes => _release?.androidApk?.size;
  double get progress => _percentage / 100;
  bool get supportsAndroidInstall => _android != null;
  bool get busy => switch (_status) {
    UpdateStatus.checking ||
    UpdateStatus.downloading ||
    UpdateStatus.installing => true,
    _ => false,
  };

  Future<void> checkOnFirstVisible() async {
    if (_status == UpdateStatus.idle) await check();
  }

  Future<void> check() async {
    if (_disposed || busy) return;
    final oldDigest = _release?.androidApk?.sha256;
    final oldPath = _apkPath;
    _release = null;
    _apkPath = null;
    _problem = null;
    _setStatus(UpdateStatus.checking);

    final SoneVersion? installed;
    try {
      final installedVersion = await _readInstalledVersion();
      if (_disposed) return;
      final displayVersion = installedVersion.isEmpty ? null : installedVersion;
      if (_installedVersion != displayVersion) {
        _installedVersion = displayVersion;
        notifyListeners();
      }
      installed = SoneVersion.parseInstalled(installedVersion);
    } catch (_) {
      _failCheck(UpdateProblem.installedVersion);
      return;
    }
    if (installed == null) {
      _failCheck(UpdateProblem.installedVersion);
      return;
    }
    if (_disposed) return;

    try {
      final candidate = await _latestRelease();
      if (_disposed) return;
      if (candidate == null) {
        _setStatus(UpdateStatus.noRelease);
      } else if (candidate.version.compareTo(installed) <= 0) {
        _setStatus(UpdateStatus.upToDate);
      } else {
        _release = candidate;
        if (oldPath != null && oldDigest == candidate.androidApk?.sha256) {
          _apkPath = oldPath;
        }
        _setStatus(
          _apkPath == null ? UpdateStatus.available : UpdateStatus.ready,
        );
      }
    } on UpdateException catch (error) {
      _failCheck(error.problem);
    } catch (_) {
      _failCheck(UpdateProblem.network);
    }
  }

  Future<void> openRelease() async {
    final page = _release?.page;
    if (_disposed || busy || page == null) return;
    var opened = false;
    try {
      opened = await _openReleasePage(page);
    } catch (_) {
      // A failure to launch the system browser is also recoverable here.
    }
    if (_disposed || _release?.page != page || busy) return;
    if (!opened || _problem == UpdateProblem.releasePage) {
      _problem = opened ? null : UpdateProblem.releasePage;
      notifyListeners();
    }
  }

  Future<void> download() async {
    final asset = _release?.androidApk;
    final android = _android;
    if (_disposed ||
        _status != UpdateStatus.available ||
        asset == null ||
        android == null) {
      return;
    }
    _problem = null;
    _percentage = 0;
    _receivedBytes = 0;
    _lastNotifiedBytes = 0;
    _setStatus(UpdateStatus.downloading);
    try {
      final apk = await android.download(asset, (received) {
        if (_disposed) return;
        final clamped = received.clamp(0, asset.size);
        final percent = asset.size > 0
            ? ((clamped * 100) ~/ asset.size).clamp(0, 100)
            : 0;
        final byteStep =
            clamped - _lastNotifiedBytes >= 131072 || clamped >= asset.size;
        _receivedBytes = clamped;
        if (percent != _percentage || byteStep) {
          _percentage = percent;
          _lastNotifiedBytes = clamped;
          notifyListeners();
        }
      });
      if (_disposed) return;
      _apkPath = apk;
      _setStatus(UpdateStatus.ready);
    } on UpdateException catch (error) {
      _failDownload(error.problem);
    } catch (_) {
      _failDownload(UpdateProblem.download);
    }
  }

  Future<void> install() async {
    final release = _release;
    final apk = _apkPath;
    final android = _android;
    if (_disposed ||
        _status != UpdateStatus.ready ||
        release == null ||
        apk == null ||
        android == null) {
      return;
    }
    _problem = null;
    _setStatus(UpdateStatus.installing);
    try {
      final result = await android.install(apk, release.version.toString());
      if (_disposed) return;
      if (result == AndroidInstallResult.permissionNeeded) {
        _problem = UpdateProblem.installPermission;
      }
      // Opening the system UI does not mean the user installed the update.
      _setStatus(UpdateStatus.ready);
    } on UpdateException catch (error) {
      _failInstall(error.problem);
    } catch (_) {
      _failInstall(UpdateProblem.installer);
    }
  }

  void _failCheck(UpdateProblem problem) {
    if (_disposed) return;
    _problem = problem;
    _setStatus(UpdateStatus.checkFailed);
  }

  void _failDownload(UpdateProblem problem) {
    if (_disposed) return;
    _problem = problem;
    _setStatus(UpdateStatus.available);
  }

  void _failInstall(UpdateProblem problem) {
    if (_disposed) return;
    _problem = problem;
    if (problem == UpdateProblem.invalidApk ||
        problem == UpdateProblem.signature) {
      _apkPath = null;
    }
    _setStatus(_apkPath == null ? UpdateStatus.available : UpdateStatus.ready);
  }

  void _setStatus(UpdateStatus status) {
    _status = status;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _close?.call();
    super.dispose();
  }
}
