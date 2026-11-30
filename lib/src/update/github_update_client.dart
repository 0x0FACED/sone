import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'github_release.dart';

const _metadataLimit = 1024 * 1024;
const _connectTimeout = Duration(seconds: 15);
const _readTimeout = Duration(seconds: 30);
const _maxRedirects = 4;

final class GitHubUpdateClient {
  final _http = HttpClient()
    ..autoUncompress = false
    ..connectionTimeout = _connectTimeout;

  Future<GitHubRelease?> latest() async {
    try {
      final response = await _get(githubLatestReleaseUrl, asset: false);
      if (response.statusCode != HttpStatus.ok) {
        final rateLimited =
            response.statusCode == HttpStatus.tooManyRequests ||
            (response.statusCode == HttpStatus.forbidden &&
                (response.headers.value('x-ratelimit-remaining') == '0' ||
                    response.headers.value(HttpHeaders.retryAfterHeader) !=
                        null));
        await response.listen(null).cancel();
        if (response.statusCode == HttpStatus.notFound) return null;
        throw UpdateException(
          rateLimited
              ? UpdateProblem.rateLimited
              : response.isRedirect
              ? UpdateProblem.invalidRelease
              : UpdateProblem.network,
        );
      }
      if (response.contentLength > _metadataLimit) {
        await response.listen(null).cancel();
        throw const UpdateException(UpdateProblem.invalidRelease);
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(_readTimeout)) {
        if (chunk.length > _metadataLimit - bytes.length) {
          throw const UpdateException(UpdateProblem.invalidRelease);
        }
        bytes.add(chunk);
      }
      return parseGitHubRelease(jsonDecode(utf8.decode(bytes.takeBytes())));
    } on FormatException {
      throw const UpdateException(UpdateProblem.invalidRelease);
    } on TimeoutException {
      throw const UpdateException(UpdateProblem.network);
    } on IOException {
      throw const UpdateException(UpdateProblem.network);
    }
  }

  Future<String> downloadAndroid(
    AndroidReleaseAsset asset,
    Directory directory,
    void Function(int received) onProgress,
  ) async {
    try {
      var url = asset.url;
      for (var redirects = 0; ; redirects++) {
        final response = await _get(url, asset: true);
        if (response.statusCode == HttpStatus.ok) {
          final file = await saveVerifiedAndroidApk(
            asset,
            directory,
            response.timeout(_readTimeout),
            contentLength: response.contentLength,
            onProgress: onProgress,
          );
          return file.path;
        }
        final isRedirect = response.isRedirect;
        final locations = response.headers[HttpHeaders.locationHeader];
        await response.listen(null).cancel();
        if (!isRedirect) throw const UpdateException(UpdateProblem.download);
        if (redirects == _maxRedirects || locations?.length != 1) {
          throw const UpdateException(UpdateProblem.invalidRelease);
        }
        final next = url.resolve(locations!.single);
        if (!isAllowedAndroidAssetRedirect(next)) {
          throw const UpdateException(UpdateProblem.invalidRelease);
        }
        url = next;
      }
    } on FormatException {
      throw const UpdateException(UpdateProblem.invalidRelease);
    } on TimeoutException {
      throw const UpdateException(UpdateProblem.download);
    } on IOException {
      throw const UpdateException(UpdateProblem.download);
    }
  }

  Future<HttpClientResponse> _get(Uri url, {required bool asset}) async {
    final request = await _http.getUrl(url).timeout(_connectTimeout);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.userAgentHeader, 'Sone updater');
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    request.headers.set(
      HttpHeaders.acceptHeader,
      asset ? 'application/octet-stream' : 'application/vnd.github+json',
    );
    if (!asset) request.headers.set('X-GitHub-Api-Version', '2022-11-28');
    return request.close().timeout(
      _connectTimeout,
      onTimeout: () {
        final error = TimeoutException('Update response timed out.');
        request.abort(error);
        throw error;
      },
    );
  }

  void close() => _http.close(force: true);
}

/// Writes only the GitHub-advertised byte count and publishes only a verified APK.
/// The caller supplies the app-private directory created by the Android host.
Future<File> saveVerifiedAndroidApk(
  AndroidReleaseAsset asset,
  Directory directory,
  Stream<List<int>> body, {
  required int contentLength,
  required void Function(int received) onProgress,
}) async {
  final path = '${directory.path}${Platform.pathSeparator}${asset.sha256}.apk';
  final partial = File('$path.part');
  final chunks = StreamIterator(body);
  RandomAccessFile? output;
  var readingBody = false;
  try {
    if (contentLength != -1 && contentLength != asset.size) {
      throw const UpdateException(UpdateProblem.integrity);
    }
    final result = _DigestSink();
    final checksum = sha256.startChunkedConversion(result);
    final file = output = await partial.open(mode: FileMode.write);
    var received = 0;
    readingBody = true;
    while (await chunks.moveNext()) {
      final chunk = chunks.current;
      if (chunk.length > asset.size - received) {
        throw const UpdateException(UpdateProblem.integrity);
      }
      await file.writeFrom(chunk);
      checksum.add(chunk);
      received += chunk.length;
      onProgress(received);
    }
    checksum.close();
    if (received != asset.size || result.digest.toString() != asset.sha256) {
      throw const UpdateException(UpdateProblem.integrity);
    }
    await file.close();
    output = null;
    return await partial.rename(path);
  } finally {
    try {
      if (readingBody) {
        await chunks.cancel();
      } else {
        await body.listen(null).cancel();
      }
    } finally {
      try {
        await output?.close();
      } finally {
        if (await partial.exists()) await partial.delete();
      }
    }
  }
}

final class _DigestSink implements Sink<Digest> {
  Digest? digest;

  @override
  void add(Digest value) => digest = value;

  @override
  void close() {}
}
