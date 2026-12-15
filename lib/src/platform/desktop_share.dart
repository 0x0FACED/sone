import 'dart:io';

import 'package:flutter/services.dart';

import '../library.dart';

const _desktopShare = MethodChannel('dev.sone.sone/desktop_share');
const _shareCacheDirName = 'sone_shared_tracks';
const _maxStaleAge = Duration(hours: 1);
const _maxKeepFiles = 4;

/// Copies an existing local audio file to the desktop OS file clipboard
/// (URI list / NSURL / CF_HDROP) so pasting into messengers or file managers
/// attaches the actual file.
///
/// Internal filenames (such as legacy `sone-transfer-*` files or cached
/// Telegram downloads) are staged with a clean human-readable filename.
Future<bool> copyFileToDesktopClipboard(
  String path, {
  String? title,
  String? artist,
  bool forceCleanCopy = false,
}) async {
  if (!(Platform.isLinux || Platform.isMacOS || Platform.isWindows) ||
      path.isEmpty) {
    return false;
  }
  try {
    final file = File(path);
    if (!await file.exists()) return false;
    final slash = path.lastIndexOf(Platform.pathSeparator);
    final unixSlash = path.lastIndexOf('/');
    final split = slash > unixSlash ? slash : unixSlash;
    final basename = split >= 0 ? path.substring(split + 1) : path;
    final needsCleanCopy =
        forceCleanCopy || basename.startsWith('sone-transfer-');
    final sharePath = needsCleanCopy
        ? await _stageCleanShareFile(
            file,
            basename: basename,
            title: title,
            artist: artist,
          )
        : path;
    final copied = await _desktopShare.invokeMethod<bool>(
      'copyFileToClipboard',
      sharePath,
    );
    return copied == true;
  } on FileSystemException {
    return false;
  } on PlatformException {
    return false;
  } on MissingPluginException {
    return false;
  }
}

Future<String> _stageCleanShareFile(
  File source, {
  required String basename,
  String? title,
  String? artist,
}) async {
  final dot = basename.lastIndexOf('.');
  final ext = dot > 0 ? basename.substring(dot) : '';
  final fallbackStem = dot > 0 ? basename.substring(0, dot) : basename;
  final cleanName = buildReadableAudioFileName(
    extension: ext,
    title: title,
    artist: artist,
    fallbackStem: fallbackStem,
  );
  final shareDir = Directory(
    '${Directory.systemTemp.path}${Platform.pathSeparator}$_shareCacheDirName',
  );
  await shareDir.create(recursive: true);
  await _pruneOldShares(shareDir);
  final target = File('${shareDir.path}${Platform.pathSeparator}$cleanName');
  await source.copy(target.path);
  return target.path;
}

Future<void> _pruneOldShares(Directory dir) async {
  try {
    final now = DateTime.now();
    final files = <({File file, DateTime modified})>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final stat = await entity.stat();
      files.add((file: entity, modified: stat.modified));
    }
    files.sort((a, b) => b.modified.compareTo(a.modified));
    for (var i = 0; i < files.length; i++) {
      final entry = files[i];
      if (i >= _maxKeepFiles || now.difference(entry.modified) > _maxStaleAge) {
        try {
          await entry.file.delete();
        } on FileSystemException {
          // Ignore locked/busy file cleanup failure.
        }
      }
    }
  } on FileSystemException {
    // Ignore cache pruning failure.
  }
}
