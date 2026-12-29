import 'dart:io';

import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import 'github_release.dart';
import 'github_update_client.dart';
import 'update_controller.dart';

const _android = MethodChannel('dev.sone.sone/updates');
const _previewDefine = bool.fromEnvironment('SONE_PREVIEW');

Future<UpdateController> createNativeUpdateController() async {
  final github = GitHubUpdateClient();
  String? packageName;
  String? installedVersion;
  if (Platform.isAndroid) {
    final info = await PackageInfo.fromPlatform();
    packageName = info.packageName;
    installedVersion = info.version;
  }
  final previewBuild =
      _previewDefine ||
      (Platform.isAndroid &&
          packageName != null &&
          packageName.endsWith('.preview'));
  return UpdateController(
    installedVersion: () async =>
        installedVersion ?? (await PackageInfo.fromPlatform()).version,
    latestRelease: github.latest,
    openReleasePage: (page) =>
        launchUrl(page, mode: LaunchMode.externalApplication),
    android: Platform.isAndroid && !previewBuild
        ? (
            download: (asset, onProgress) async {
              final path = await _android.invokeMethod<String>(
                'getUpdateDirectory',
              );
              if (path == null || path.isEmpty) {
                throw const UpdateException(UpdateProblem.download);
              }
              return github.downloadAndroid(asset, Directory(path), onProgress);
            },
            install: _installAndroidUpdate,
          )
        : null,
    close: github.close,
    previewBuild: previewBuild,
  );
}

Future<AndroidInstallResult> _installAndroidUpdate(
  String path,
  String version,
) async {
  try {
    final result = await _android.invokeMethod<String>('installUpdate', {
      'path': path,
      'version': version,
    });
    return switch (result) {
      'opened' => AndroidInstallResult.opened,
      'permissionNeeded' => AndroidInstallResult.permissionNeeded,
      _ => throw const UpdateException(UpdateProblem.installer),
    };
  } on PlatformException catch (error) {
    throw UpdateException(switch (error.code) {
      'invalid_apk' => UpdateProblem.invalidApk,
      'incompatible_signature' => UpdateProblem.signature,
      _ => UpdateProblem.installer,
    });
  }
}
