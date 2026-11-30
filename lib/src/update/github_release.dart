/// Release assets carry the tag so downloads stay distinguishable:
/// `sone-v1.0.1-android.apk`.
String androidUpdateFilename(String tag) => 'sone-$tag-android.apk';

/// Assets published before versioned filenames; still accepted so the latest
/// APK remains installable and old clients can reach the compatibility alias.
const legacyAndroidUpdateFilename = 'sone-android.apk';

const maxAndroidUpdateBytes = 512 * 1024 * 1024;

const _owner = '0x0FACED';
const _repo = 'sone';
const _github = 'https://github.com';

final githubLatestReleaseUrl = Uri.https(
  'api.github.com',
  '/repos/$_owner/$_repo/releases/latest',
);

final class SoneVersion implements Comparable<SoneVersion> {
  const SoneVersion._(this._major, this._minor, this._patch);

  static final _stable = RegExp(
    r'^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$',
  );
  static final _build = RegExp(r'\+[1-9][0-9]*$');

  final int _major;
  final int _minor;
  final int _patch;

  static SoneVersion? parseInstalled(String version) {
    final separator = version.indexOf('+');
    if (separator < 0) return _parseStable(version);
    final build = _build.matchAsPrefix(version, separator);
    if (build?.end != version.length) return null;
    return _parseStable(version.substring(0, separator));
  }

  static SoneVersion? _parseStable(String version) {
    final match = _stable.firstMatch(version);
    if (match == null || match.end != version.length) return null;
    final major = int.tryParse(match[1]!);
    final minor = int.tryParse(match[2]!);
    final patch = int.tryParse(match[3]!);
    if (major == null || minor == null || patch == null) return null;
    return SoneVersion._(major, minor, patch);
  }

  @override
  int compareTo(SoneVersion other) {
    final major = _major.compareTo(other._major);
    if (major != 0) return major;
    final minor = _minor.compareTo(other._minor);
    if (minor != 0) return minor;
    return _patch.compareTo(other._patch);
  }

  @override
  String toString() => '$_major.$_minor.$_patch';
}

final class GitHubRelease {
  const GitHubRelease._(this.version, this.page, this.androidApk);

  final SoneVersion version;
  final Uri page;
  final AndroidReleaseAsset? androidApk;
}

final class AndroidReleaseAsset {
  const AndroidReleaseAsset._(this.url, this.size, this.sha256);

  final Uri url;
  final int size;
  final String sha256;
}

final _sha256 = RegExp(r'^sha256:([a-fA-F0-9]{64})$');

/// Parses the single public stable release exposed by GitHub.
/// Missing or unverifiable Android metadata never enables an in-app download.
GitHubRelease? parseGitHubRelease(Object? value) {
  if (value is! Map<String, Object?> ||
      value['draft'] is! bool ||
      value['prerelease'] is! bool) {
    throw const FormatException('Invalid GitHub release.');
  }
  if (value['draft'] == true || value['prerelease'] == true) return null;
  final published = value['published_at'];
  if (published == null) return null;
  final tag = value['tag_name'];
  final version = tag is String && tag.startsWith('v')
      ? SoneVersion._parseStable(tag.substring(1))
      : null;
  final tagPath = 'releases/tag/$tag';
  if (published is! String ||
      DateTime.tryParse(published) == null ||
      version == null ||
      tag is! String ||
      !_isExpectedGitHubUrl(value['html_url'], tagPath)) {
    throw const FormatException('Invalid Sone release.');
  }
  return GitHubRelease._(
    version,
    Uri.parse('$_github/$_owner/$_repo/$tagPath'),
    _androidAsset(value['assets'], tag),
  );
}

AndroidReleaseAsset? _androidAsset(Object? assets, String tag) {
  if (assets is! List<Object?>) return null;
  for (final name in [
    androidUpdateFilename(tag),
    legacyAndroidUpdateFilename,
  ]) {
    final matches = [
      for (final item in assets)
        if (item is Map<String, Object?> && item['name'] == name) item,
    ];
    if (matches.isEmpty) continue;
    if (matches.length != 1) return null;
    return _verifiedAndroidAsset(matches.single, tag, name);
  }
  return null;
}

AndroidReleaseAsset? _verifiedAndroidAsset(
  Map<String, Object?> apk,
  String tag,
  String name,
) {
  final path = 'releases/download/$tag/$name';
  if (apk['state'] != 'uploaded') return null;
  final size = apk['size'];
  final digest = apk['digest'];
  if (size is! int ||
      size <= 0 ||
      size > maxAndroidUpdateBytes ||
      digest is! String ||
      !_isExpectedGitHubUrl(apk['browser_download_url'], path)) {
    return null;
  }
  final checksum = _sha256.firstMatch(digest);
  if (checksum == null || checksum.end != digest.length) return null;
  return AndroidReleaseAsset._(
    Uri.parse('$_github/$_owner/$_repo/$path'),
    size,
    checksum[1]!.toLowerCase(),
  );
}

bool _isExpectedGitHubUrl(Object? value, String path) {
  const prefix = '$_github/';
  if (value is! String || !value.startsWith(prefix)) return false;
  final ownerEnd = value.indexOf('/', prefix.length);
  return ownerEnd != -1 &&
      value.substring(prefix.length, ownerEnd).toLowerCase() ==
          _owner.toLowerCase() &&
      value.substring(ownerEnd) == '/$_repo/$path';
}

bool isAllowedAndroidAssetRedirect(Uri uri) =>
    uri.scheme == 'https' &&
    uri.authority == uri.host &&
    !uri.hasFragment &&
    switch (uri.host) {
      'release-assets.githubusercontent.com' ||
      'objects.githubusercontent.com' ||
      'github-releases.githubusercontent.com' => true,
      _ => false,
    };

enum UpdateProblem {
  installedVersion,
  network,
  rateLimited,
  invalidRelease,
  releasePage,
  download,
  integrity,
  installPermission,
  signature,
  invalidApk,
  installer,
}

final class UpdateException implements Exception {
  const UpdateException(this.problem);

  final UpdateProblem problem;
}
