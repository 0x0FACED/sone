import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/update/github_release.dart';
import 'package:sone/src/update/github_update_client.dart';
import 'package:sone/src/update/update_controller.dart';

const _repo = 'https://github.com/0x0FACED/sone';
const _apk = [0x50, 0x4b, 0x03, 0x04, 0x01, 0x02];
final _digest = sha256.convert(_apk).toString();

Map<String, Object?> _metadata({String tag = 'v1.10.0'}) => {
  'draft': false,
  'prerelease': false,
  'published_at': '2026-03-01T10:00:00Z',
  'tag_name': tag,
  'html_url': '$_repo/releases/tag/$tag',
  'assets': [_asset(tag)],
};

Map<String, Object?> _asset(String tag) => {
  'name': androidUpdateFilename(tag),
  'state': 'uploaded',
  'size': _apk.length,
  'digest': 'sha256:$_digest',
  'browser_download_url':
      '$_repo/releases/download/$tag/${androidUpdateFilename(tag)}',
};

void main() {
  group('GitHub release metadata', () {
    test('validates the stable tag and the exact Android asset', () {
      final release = parseGitHubRelease(_metadata())!;
      expect(release.page.toString(), '$_repo/releases/tag/v1.10.0');
      expect(release.version.toString(), '1.10.0');
      expect(release.androidApk?.sha256, _digest);
      expect(release.androidApk?.size, _apk.length);
      expect(
        release.androidApk?.url.toString(),
        '$_repo/releases/download/v1.10.0/sone-v1.10.0-android.apk',
      );
    });

    test('accepts the unversioned asset published by older releases', () {
      final legacyTag = 'v1.10.0';
      final legacy = {
        'name': legacyAndroidUpdateFilename,
        'state': 'uploaded',
        'size': _apk.length,
        'digest': 'sha256:$_digest',
        'browser_download_url':
            '$_repo/releases/download/$legacyTag/$legacyAndroidUpdateFilename',
      };
      final release = parseGitHubRelease(_metadata()..['assets'] = [legacy])!;
      expect(
        release.androidApk?.url.toString(),
        '$_repo/releases/download/$legacyTag/$legacyAndroidUpdateFilename',
      );
    });

    test('prefers the versioned asset over the compatibility alias', () {
      final tag = 'v1.10.0';
      final legacy = {
        'name': legacyAndroidUpdateFilename,
        'state': 'uploaded',
        'size': _apk.length,
        'digest': 'sha256:$_digest',
        'browser_download_url':
            '$_repo/releases/download/$tag/$legacyAndroidUpdateFilename',
      };
      final release = parseGitHubRelease(
        _metadata()..['assets'] = [legacy, _asset(tag)],
      )!;
      expect(
        release.androidApk?.url.toString(),
        '$_repo/releases/download/$tag/sone-$tag-android.apk',
      );
    });

    test(
      'returns no usable release for drafts, prereleases and unpublished releases',
      () {
        expect(parseGitHubRelease(_metadata()..['draft'] = true), isNull);
        expect(parseGitHubRelease(_metadata()..['prerelease'] = true), isNull);
        expect(
          parseGitHubRelease(_metadata()..['published_at'] = null),
          isNull,
        );
      },
    );

    test('rejects non-CI tags and release pages outside the exact tag', () {
      for (final tag in [
        '1.10.0',
        'V1.10.0',
        'v01.10.0',
        'v1.10.0-beta.1',
        'v1.10.0+2',
        'v1.10.0\n',
        'v9223372036854775808.0.0',
      ]) {
        expect(
          () => parseGitHubRelease(_metadata(tag: tag)),
          throwsFormatException,
        );
      }
      for (final page in [
        'http://github.com/0x0FACED/sone/releases/tag/v1.10.0',
        'https://github.com.evil.example/0x0FACED/sone/releases/tag/v1.10.0',
        'https://github.com@evil.example/0x0FACED/sone/releases/tag/v1.10.0',
        'https://github.com:444/0x0FACED/sone/releases/tag/v1.10.0',
        'https://github.com/0x0FACED/lira/releases/tag/v1.10.0',
        '$_repo/releases/tag/v1.11.0',
        '$_repo/releases/tag/v1.10.0?next=evil',
        '$_repo/releases/tag/v1.10.0#evil',
        '$_repo/releases/tag/%761.10.0',
      ]) {
        expect(
          () => parseGitHubRelease(_metadata()..['html_url'] = page),
          throwsFormatException,
        );
      }
    });

    test(
      'keeps the validated release page but rejects unsafe or ambiguous APKs',
      () {
        final valid = _asset('v1.10.0');
        final invalid = [
          {...valid, 'name': 'sone-android.apk.part'},
          {...valid, 'state': 'new'},
          {...valid, 'size': 0},
          {...valid, 'size': maxAndroidUpdateBytes + 1},
          {...valid, 'size': _apk.length.toDouble()},
          {...valid, 'digest': null},
          {...valid, 'digest': 'md5:$_digest'},
          {...valid, 'digest': 'sha256:$_digest\n'},
          {...valid, 'digest': 'sha256:${'g' * 64}'},
          {
            ...valid,
            'browser_download_url': _asset('v1.9.9')['browser_download_url'],
          },
          {
            ...valid,
            'browser_download_url': 'https://evil.example/sone-android.apk',
          },
        ];
        for (final asset in invalid) {
          final release = parseGitHubRelease(_metadata()..['assets'] = [asset]);
          expect(release?.page, isNotNull);
          expect(release?.androidApk, isNull, reason: '$asset');
        }
        expect(
          parseGitHubRelease(
            _metadata()..['assets'] = [valid, valid],
          )?.androidApk,
          isNull,
        );
      },
    );

    test(
      'only follows the known HTTPS asset hosts with no credential or port injection',
      () {
        expect(
          isAllowedAndroidAssetRedirect(
            Uri.parse(
              'https://release-assets.githubusercontent.com/github-production-release-asset/?signature=x',
            ),
          ),
          isTrue,
        );
        for (final location in [
          'https://objects.githubusercontent.com.evil.example/asset',
          'https://evil.example@objects.githubusercontent.com/asset',
          'http://objects.githubusercontent.com/asset',
          'https://objects.githubusercontent.com:4321/asset',
          'https://objects.githubusercontent.com/asset#fragment',
          'https://github.com/0x0FACED/sone/releases/download/latest/sone-android.apk',
          'https://127.0.0.1/asset',
          '//objects.githubusercontent.com/asset',
        ]) {
          expect(
            isAllowedAndroidAssetRedirect(Uri.parse(location)),
            isFalse,
            reason: location,
          );
        }
      },
    );
  });

  group('Android APK integrity', () {
    late Directory cache;
    late AndroidReleaseAsset asset;

    setUp(() async {
      cache = await Directory.systemTemp.createTemp('sone-update-');
      asset = parseGitHubRelease(_metadata())!.androidApk!;
    });

    tearDown(() => cache.delete(recursive: true));

    test(
      'publishes the complete verified bytes and removes the partial file',
      () async {
        final progress = <int>[];
        final file = await saveVerifiedAndroidApk(
          asset,
          cache,
          Stream.fromIterable([_apk.sublist(0, 3), _apk.sublist(3)]),
          contentLength: _apk.length,
          onProgress: progress.add,
        );
        expect(file.path.endsWith('$_digest.apk'), isTrue);
        expect(await file.readAsBytes(), _apk);
        expect(progress, [3, _apk.length]);
        expect(await cache.list().map((entry) => entry.path).toList(), [
          file.path,
        ]);
      },
    );

    test(
      'discards a same-size corruption, truncated or oversized body',
      () async {
        for (final bytes in [
          [..._apk.take(_apk.length - 1), 0x99],
          _apk.take(_apk.length - 1).toList(),
          [..._apk, 0x99],
        ]) {
          await expectLater(
            saveVerifiedAndroidApk(
              asset,
              cache,
              Stream.value(bytes),
              contentLength: -1,
              onProgress: (_) {},
            ),
            throwsA(
              isA<UpdateException>().having(
                (error) => error.problem,
                'problem',
                UpdateProblem.integrity,
              ),
            ),
          );
          expect(await cache.list().isEmpty, isTrue);
        }
      },
    );

    test(
      'cancels the response and clears a stale partial on length mismatch',
      () async {
        await File(
          '${cache.path}${Platform.pathSeparator}$_digest.apk.part',
        ).writeAsBytes(_apk);
        var canceled = false;
        final body = StreamController<List<int>>(
          onCancel: () {
            canceled = true;
          },
        );
        await expectLater(
          saveVerifiedAndroidApk(
            asset,
            cache,
            body.stream,
            contentLength: _apk.length + 1,
            onProgress: (_) => fail('No bytes should be processed.'),
          ),
          throwsA(
            isA<UpdateException>().having(
              (error) => error.problem,
              'problem',
              UpdateProblem.integrity,
            ),
          ),
        );
        expect(canceled, isTrue);
        expect(await cache.list().isEmpty, isTrue);
        await body.close();
      },
    );

    test('clears the partial when the download stream fails', () async {
      Stream<List<int>> interrupted() async* {
        yield _apk.sublist(0, 3);
        throw const SocketException('Interrupted download');
      }

      await expectLater(
        saveVerifiedAndroidApk(
          asset,
          cache,
          interrupted(),
          contentLength: _apk.length,
          onProgress: (_) {},
        ),
        throwsA(isA<SocketException>()),
      );
      expect(await cache.list().isEmpty, isTrue);
    });
  });

  group('Updater version and actions', () {
    test(
      'compares numerically without treating an installed build number as a release',
      () {
        final installed = SoneVersion.parseInstalled('1.9.99+202')!;
        final latest = parseGitHubRelease(_metadata())!.version;
        expect(latest.compareTo(installed), greaterThan(0));
        expect(latest.compareTo(SoneVersion.parseInstalled('1.10.0+500')!), 0);
        expect(
          latest.compareTo(SoneVersion.parseInstalled('2.0.0+1')!),
          lessThan(0),
        );
        expect(SoneVersion.parseInstalled('1.10.0+bad'), isNull);
      },
    );

    test(
      'checks automatically once, distinguishes no public release, and retries explicitly',
      () async {
        final first = Completer<GitHubRelease?>();
        var requests = 0;
        final controller = UpdateController(
          installedVersion: () async => '1.10.0+3',
          latestRelease: () async {
            requests++;
            if (requests == 1) return first.future;
            return parseGitHubRelease(_metadata());
          },
          openReleasePage: (_) async => false,
        );
        addTearDown(controller.dispose);

        expect(requests, 0);
        final check = controller.checkOnFirstVisible();
        await controller.checkOnFirstVisible();
        expect(controller.installedVersion, '1.10.0+3');
        expect(controller.status, UpdateStatus.checking);
        first.complete(null);
        await check;
        expect(controller.status, UpdateStatus.noRelease);
        expect(controller.release, isNull);
        await controller.checkOnFirstVisible();
        expect(requests, 1);
        await controller.check();
        expect(requests, 2);
        expect(controller.status, UpdateStatus.upToDate);
        expect(controller.release, isNull);
      },
    );

    test(
      'a check only offers the APK; downloading and opening the installer are separate actions',
      () async {
        var downloads = 0;
        var installations = 0;
        final controller = UpdateController(
          installedVersion: () async => '1.9.99+202',
          latestRelease: () async => parseGitHubRelease(_metadata()),
          openReleasePage: (_) async => true,
          android: (
            download: (asset, notify) async {
              downloads++;
              notify(asset.size);
              return '/private/cache/$_digest.apk';
            },
            install: (path, version) async {
              installations++;
              expect(path, '/private/cache/$_digest.apk');
              expect(version, '1.10.0');
              return installations == 1
                  ? AndroidInstallResult.permissionNeeded
                  : AndroidInstallResult.opened;
            },
          ),
        );
        addTearDown(controller.dispose);

        await controller.checkOnFirstVisible();
        await controller.install();
        expect(downloads, 0);
        expect(installations, 0);
        expect(controller.status, UpdateStatus.available);

        await controller.download();
        expect(downloads, 1);
        expect(installations, 0);
        expect(controller.status, UpdateStatus.ready);
        expect(controller.progress, 1);

        await controller.install();
        expect(controller.problem, UpdateProblem.installPermission);
        expect(controller.status, UpdateStatus.ready);
        await controller.install();
        expect(installations, 2);
        expect(controller.problem, isNull);
        expect(controller.status, UpdateStatus.ready);
      },
    );
  });
}
