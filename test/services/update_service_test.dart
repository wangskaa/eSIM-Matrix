import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:nlpa2/services/update_service.dart';

class _StreamingMockClient extends http.BaseClient {
  _StreamingMockClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest request) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _handler(request);
}

void main() {
  const validSha256 =
      '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

  group('UpdateService URL trust & Android integrity requirements', () {
    test('pins trusted GitHub URLs to the project releases path', () {
      expect(
        UpdateService.isTrustedUpdateUrl(
          'https://github.com/wangskaa/eSIM-Matrix/releases/tag/v1.4.8',
        ),
        isTrue,
      );
      expect(
        UpdateService.isTrustedUpdateUrl(
          'https://github.com/wangskaa/eSIM-Matrix/releases/download/v1.4.8/eSIM-Matrix-v1.4.8.apk',
          forAndroidApk: true,
        ),
        isTrue,
      );
      for (final bad in const [
        'https://github.com/attacker/eSIM-Matrix/releases/download/v1.4.8/evil.apk',
        'https://raw.githubusercontent.com/attacker/repo/main/evil.apk',
        'https://github.com/wangskaa/eSIM-Matrix/releases/download/../other/evil.apk',
        'https://github.com/wangskaa/eSIM-Matrix/releases/tag/v1.4.8',
        'http://github.com/hg552/eSIM-Matrix/releases/download/v1.4.8/app.apk',
        'https://user@github.com/hg552/eSIM-Matrix/releases/download/v1.4.8/app.apk',
      ]) {
        expect(
          UpdateService.isTrustedUpdateUrl(bad, forAndroidApk: true),
          isFalse,
          reason: 'Expected Android APK URL to be rejected: $bad',
        );
      }
    });

    test('Android update entries require both a trusted APK download_url and 64-hex sha256', () {
      final service = UpdateService();
      final missingSha = service.mapToUpdateInfoForTesting({
        'version': '1.4.8',
        'build': 148,
        'url': 'https://github.com/wangskaa/eSIM-Matrix/releases/tag/v1.4.8',
        'download_url':
            'https://github.com/wangskaa/eSIM-Matrix/releases/download/v1.4.8/eSIM-Matrix-v1.4.8.apk',
      }, isAndroid: true);
      expect(missingSha, isNull);

      final untrustedRepo = service.mapToUpdateInfoForTesting({
        'version': '1.4.8',
        'build': 148,
        'url': 'https://github.com/attacker/evil/releases/tag/v1.4.8',
        'download_url':
            'https://github.com/attacker/evil/releases/download/v1.4.8/evil.apk',
        'sha256': validSha256,
      }, isAndroid: true);
      expect(untrustedRepo, isNull);

      final valid = service.mapToUpdateInfoForTesting({
        'version': '1.4.8',
        'build': 148,
        'url': 'https://github.com/wangskaa/eSIM-Matrix/releases/tag/v1.4.8',
        'download_url':
            'https://github.com/wangskaa/eSIM-Matrix/releases/download/v1.4.8/eSIM-Matrix-v1.4.8.apk',
        'sha256': validSha256.toUpperCase(),
      }, isAndroid: true);
      expect(valid, isNotNull);
      expect(valid!.sha256, validSha256);

      // Desktop updates remain allowed to point at the trusted release page without APK sha256.
      final desktop = service.mapToUpdateInfoForTesting({
        'version': '1.4.8',
        'build': 148,
        'url': 'https://github.com/wangskaa/eSIM-Matrix/releases/tag/v1.4.8',
      }, isAndroid: false);
      expect(desktop, isNotNull);
      expect(desktop!.sha256, isNull);
    });

    test('aborts update feed streaming when response exceeds maxFeedBytes', () async {
      final oversizedClient = _StreamingMockClient((_) async {
        final chunks = Stream<List<int>>.fromIterable(
          List<List<int>>.generate(
            20,
            (_) => List<int>.filled(64 * 1024, 0x20),
          ),
        );
        return http.StreamedResponse(chunks, 200);
      });
      final service = UpdateService(httpClient: oversizedClient);
      final body = await service.fetchFeedBodyForTesting(
        Uri.parse('https://github.com/wangskaa/eSIM-Matrix/releases/download/update-feed/update_feed.json'),
      );
      expect(body, isNull);

      final validClient = _StreamingMockClient((_) async {
        return http.StreamedResponse(
          Stream<List<int>>.value(utf8.encode('{"android":{}}')),
          200,
        );
      });
      final okService = UpdateService(httpClient: validClient);
      final okBody = await okService.fetchFeedBodyForTesting(
        Uri.parse('https://github.com/wangskaa/eSIM-Matrix/releases/download/update-feed/update_feed.json'),
      );
      expect(okBody, '{"android":{}}');
    });

    test('follows trusted GitHub CDN HTTPS redirects and blocks cleartext or foreign redirects', () async {
      final feedUri = Uri.parse(
        'https://github.com/wangskaa/eSIM-Matrix/releases/download/update-feed/update_feed.json',
      );
      final cdnFollowSeen = <Uri>[];
      final cdnRedirectClient = _StreamingMockClient((req) async {
        expect(req.followRedirects, isFalse);
        cdnFollowSeen.add(req.url);
        if (cdnFollowSeen.length == 1) {
          return http.StreamedResponse(
            const Stream<List<int>>.empty(),
            302,
            headers: {
              'location':
                  'https://objects.githubusercontent.com/github-production-release-asset-1/update_feed.json',
            },
          );
        }
        return http.StreamedResponse(
          Stream<List<int>>.value(utf8.encode('{"android":{}}')),
          200,
        );
      });
      final okRedirectBody = await UpdateService(httpClient: cdnRedirectClient)
          .fetchFeedBodyForTesting(feedUri);
      expect(okRedirectBody, '{"android":{}}');
      expect(cdnFollowSeen, hasLength(2));

      var cleartextHops = 0;
      final downgradeClient = _StreamingMockClient((req) async {
        cleartextHops++;
        return http.StreamedResponse(
          const Stream<List<int>>.empty(),
          302,
          headers: {
            'location':
                'http://objects.githubusercontent.com/github-production-release-asset-1/update_feed.json',
          },
        );
      });
      final downgraded = await UpdateService(httpClient: downgradeClient)
          .fetchFeedBodyForTesting(feedUri);
      expect(downgraded, isNull);
      expect(cleartextHops, 1);

      var foreignHops = 0;
      final foreignRedirectClient = _StreamingMockClient((req) async {
        foreignHops++;
        return http.StreamedResponse(
          const Stream<List<int>>.empty(),
          302,
          headers: {'location': 'https://evil.example/update_feed.json'},
        );
      });
      final foreign = await UpdateService(httpClient: foreignRedirectClient)
          .fetchFeedBodyForTesting(feedUri);
      expect(foreign, isNull);
      expect(foreignHops, 1);
    });

    test('trusts default self-hosted Cloudflare CDN mirror and APK path', () {
      expect(
        UpdateService.isTrustedFeedFetchUri(
          Uri.parse('https://esim-cdn.758777.xyz/update_feed.json'),
        ),
        isTrue,
      );
      expect(
        UpdateService.isTrustedUpdateUrl(
          'https://esim-cdn.758777.xyz/releases/download/v1.4.8/eSIM-Matrix-v1.4.8.apk',
          forAndroidApk: true,
        ),
        isTrue,
      );
      expect(
        UpdateService.isTrustedUpdateUrl(
          'https://esim-cdn.758777.xyz/releases/download/v1.4.8/not-an-apk.zip',
          forAndroidApk: true,
        ),
        isFalse,
      );
      final cdnInfo = UpdateService().mapToUpdateInfoForTesting(
        {
          'version': '1.4.8',
          'build': 100,
          'url': 'https://github.com/wangskaa/eSIM-Matrix/releases/tag/v1.4.8',
          'download_url':
              'https://esim-cdn.758777.xyz/releases/download/v1.4.8/eSIM-Matrix-v1.4.8.apk',
          'sha256':
              '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
        },
        isAndroid: true,
        sourceFeedUrl: 'https://esim-cdn.758777.xyz/update_feed.json',
      );
      expect(cdnInfo, isNotNull);
      expect(
        cdnInfo!.fallbackDownloadUrl,
        'https://github.com/wangskaa/eSIM-Matrix/releases/download/v1.4.8/eSIM-Matrix-v1.4.8.apk',
      );
      expect(cdnInfo.fallbackFeedUrl, UpdateService.fallbackGithubFeedUrl);

      final unrewrittenGithubInfo = UpdateService().mapToUpdateInfoForTesting(
        {
          'version': '1.4.8',
          'build': 100,
          'url': 'https://github.com/wangskaa/eSIM-Matrix/releases/tag/v1.4.8',
          'download_url':
              'https://github.com/wangskaa/eSIM-Matrix/releases/download/v1.4.8/eSIM-Matrix-v1.4.8.apk',
          'sha256':
              '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
        },
        isAndroid: true,
        sourceFeedUrl: 'https://esim-cdn.758777.xyz/update_feed.json',
      );
      expect(unrewrittenGithubInfo, isNotNull);
      expect(
        unrewrittenGithubInfo!.sourceFeedUrl,
        UpdateService.fallbackGithubFeedUrl,
      );
    });
  });
}
