import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show BytesBuilder;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import '../settings/app_settings.dart';
import '../utils/platform_adapter.dart';
import 'package:logging/logging.dart';
import 'cdn_config.dart';
import 'update_feed.dart';

class UpdateInfo {
  final String version;
  final int build;
  final String url;
  final String? downloadUrl;
  final String? changelog;
  final String? sha256;
  final String? sourceFeedUrl;
  final String? fallbackDownloadUrl;
  final String? fallbackFeedUrl;

  UpdateInfo({
    required this.version,
    required this.build,
    required this.url,
    this.downloadUrl,
    this.changelog,
    this.sha256,
    this.sourceFeedUrl,
    this.fallbackDownloadUrl,
    this.fallbackFeedUrl,
  });
}

class UpdateService {
  UpdateService({http.Client? httpClient}) : _httpClient = httpClient;

  static final Logger _log = Logger('UpdateService');
  static const int maxFeedBytes = 512 * 1024;
  static const Duration _feedRequestTimeout = Duration(seconds: 15);
  static const String _defaultGithubRepoPrefix = '/wangskaa/esim-matrix/';

  final http.Client? _httpClient;

  /// Direct GitHub Releases fallback feed (canonical source published by CI).
  static const String fallbackGithubFeedUrl =
      'https://github.com/wangskaa/eSIM-Matrix/releases/download/update-feed/update_feed.json';

  /// Set with `--dart-define=APP_UPDATE_FEED_URL=...` at build time.
  static const String _configuredConfigUrl = String.fromEnvironment(
    'APP_UPDATE_FEED_URL',
  );

  static String get _trimmedConfiguredConfigUrl => _configuredConfigUrl.trim();

  static bool get _usesDefaultOrCdnFeed {
    final configured = _trimmedConfiguredConfigUrl;
    if (configured.isEmpty) return true;
    final configuredUri = Uri.tryParse(configured);
    final cdnUri = Uri.tryParse(CdnConfig.updateFeedUrl);
    final defaultCdnUri = Uri.tryParse(
      '${CdnConfig.defaultBaseUrl}/update_feed.json',
    );
    bool sameEndpoint(Uri? a, Uri? b) =>
        a != null &&
        b != null &&
        a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
        a.host.toLowerCase() == b.host.toLowerCase() &&
        a.port == b.port &&
        a.path == b.path;
    return sameEndpoint(configuredUri, cdnUri) ||
        sameEndpoint(configuredUri, defaultCdnUri);
  }

  /// The primary feed this build reads (defaults to self-hosted CF Edge CDN
  /// with automatic fallback to [fallbackGithubFeedUrl]).
  static String get configUrl => _trimmedConfiguredConfigUrl.isEmpty
      ? CdnConfig.updateFeedUrl
      : _trimmedConfiguredConfigUrl;

  static String _expectedGithubRepoPrefix() {
    final feedUri = Uri.tryParse(configUrl);
    if (feedUri != null) {
      final host = feedUri.host.toLowerCase();
      if ((host == 'github.com' || host == 'raw.githubusercontent.com') &&
          feedUri.pathSegments.length >= 2) {
        final owner = feedUri.pathSegments[0].toLowerCase();
        final repo = feedUri.pathSegments[1].toLowerCase();
        if (owner.isNotEmpty && repo.isNotEmpty) {
          return '/$owner/$repo/';
        }
      }
    }
    return _defaultGithubRepoPrefix;
  }

  /// Validates that an update page or APK download URL uses HTTPS and points
  /// to the expected repository's GitHub Releases path (or an explicitly
  /// configured custom update host).
  static bool isTrustedUpdateUrl(String? raw, {bool forAndroidApk = false}) {
    if (raw == null) return false;
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.contains('\\')) return false;
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        uri.scheme.toLowerCase() != 'https' ||
        !uri.hasAuthority ||
        uri.userInfo.isNotEmpty ||
        uri.pathSegments.any((segment) => segment == '..' || segment == '.')) {
      return false;
    }
    final host = uri.host.toLowerCase();
    final path = uri.path.toLowerCase();
    final repoPrefix = _expectedGithubRepoPrefix();

    if (host == 'github.com') {
      if (forAndroidApk) {
        return path.startsWith('${repoPrefix}releases/download/') &&
            path.endsWith('.apk');
      }
      return path.startsWith('${repoPrefix}releases/');
    }

    final configuredFeedUri = Uri.tryParse(configUrl);
    final configuredFeedHost = configuredFeedUri?.host.toLowerCase();
    final isCustomNonGithubFeedHost =
        configuredFeedHost != null &&
        configuredFeedHost.isNotEmpty &&
        configuredFeedHost != 'github.com' &&
        !configuredFeedHost.endsWith('.githubusercontent.com') &&
        host == configuredFeedHost;
    if (isCustomNonGithubFeedHost) {
      return !forAndroidApk || path.endsWith('.apk');
    }

    return false;
  }

  static const _certChannel = MethodChannel('ee.nekoko.certificate_plugin');
  static const int _maxFeedRedirects = 5;
  static const Set<String> _githubReleaseCdnHosts = <String>{
    'objects.githubusercontent.com',
    'release-assets.githubusercontent.com',
  };

  /// Validates every hop (initial URL and any 3xx Location target) when
  /// fetching `update_feed.json`.
  @visibleForTesting
  static bool isTrustedFeedFetchUri(Uri? uri) {
    if (uri == null ||
        uri.scheme.toLowerCase() != 'https' ||
        !uri.hasAuthority ||
        uri.userInfo.isNotEmpty ||
        uri.toString().contains('\\') ||
        uri.pathSegments.any((segment) => segment == '..' || segment == '.')) {
      return false;
    }
    final host = uri.host.toLowerCase();
    final path = uri.path.toLowerCase();
    final repoPrefix = _expectedGithubRepoPrefix();

    final configuredFeedUri = Uri.tryParse(configUrl);
    final configuredFeedHost = configuredFeedUri?.host.toLowerCase();
    final isGithubFeed =
        configuredFeedHost == null ||
        configuredFeedHost == 'github.com' ||
        configuredFeedHost == 'raw.githubusercontent.com';
    final allowDefaultGithubFallback = isGithubFeed || _usesDefaultOrCdnFeed;

    if (configuredFeedHost != null &&
        configuredFeedHost.isNotEmpty &&
        !isGithubFeed &&
        !configuredFeedHost.endsWith('.githubusercontent.com') &&
        host == configuredFeedHost) {
      return true;
    }

    if (allowDefaultGithubFallback) {
      if (host == 'github.com' || host == 'raw.githubusercontent.com') {
        return path.startsWith(repoPrefix);
      }
      return _githubReleaseCdnHosts.contains(host);
    }
    return false;
  }

  Future<String?> _fetchFeedBody(Uri uri) async {
    http.Client? tempClient;
    try {
      final client = _httpClient ?? (tempClient = http.Client());
      var currentUri = uri;
      var hops = 0;
      while (true) {
        if (!isTrustedFeedFetchUri(currentUri)) {
          _log.warning('Rejected untrusted update feed hop: $currentUri');
          return null;
        }
        final request = http.Request('GET', currentUri)
          ..followRedirects = false;
        final streamed = await client.send(request).timeout(_feedRequestTimeout);
        final status = streamed.statusCode;
        if (status >= 300 && status < 400) {
          final location = streamed.headers['location']?.trim();
          await streamed.stream
              .drain<void>()
              .timeout(const Duration(seconds: 5))
              .catchError((Object _) {});
          if (location == null || location.isEmpty) {
            _log.warning('Update feed HTTP $status without Location header');
            return null;
          }
          if (++hops > _maxFeedRedirects) {
            _log.warning('Update feed exceeded $_maxFeedRedirects redirects');
            return null;
          }
          currentUri = currentUri.resolve(location);
          continue;
        }
        if (status != 200) {
          await streamed.stream
              .drain<void>()
              .timeout(const Duration(seconds: 5))
              .catchError((Object _) {});
          _log.warning('Failed to fetch update config: $status');
          return null;
        }
        final contentLength = streamed.contentLength;
        if (contentLength != null && contentLength > maxFeedBytes) {
          unawaited(
            streamed.stream.listen(null).cancel().catchError((Object _) {}),
          );
          _log.warning(
            'Rejected oversized update feed ($contentLength bytes > $maxFeedBytes)',
          );
          return null;
        }
        final builder = BytesBuilder(copy: false);
        await for (final chunk in streamed.stream.timeout(_feedRequestTimeout)) {
          if (builder.length + chunk.length > maxFeedBytes) {
            _log.warning(
              'Update feed stream exceeded $maxFeedBytes bytes; aborting',
            );
            return null;
          }
          builder.add(chunk);
        }
        return utf8.decode(builder.takeBytes());
      }
    } finally {
      tempClient?.close();
    }
  }

  Future<UpdateInfo?> checkForUpdates() async {
    try {
      final os = PlatformX.operatingSystem;

      // Update check only applies to Android, Windows and Linux
      if (os != 'android' && os != 'windows' && os != 'linux') {
        _log.info('Update check skipped for OS: $os');
        return null;
      }

      final candidateFeeds = <String>[
        configUrl,
        if (configUrl != fallbackGithubFeedUrl && _usesDefaultOrCdnFeed)
          fallbackGithubFeedUrl,
      ];

      Map<dynamic, dynamic>? config;
      String activeFeedUrl = configUrl;
      for (final candidate in candidateFeeds) {
        final feedUri = Uri.tryParse(candidate);
        if (feedUri == null || feedUri.scheme.toLowerCase() != 'https') {
          _log.warning('Rejected non-HTTPS update feed URL');
          continue;
        }
        String? body;
        try {
          body = await _fetchFeedBody(feedUri);
        } catch (e) {
          _log.warning('Failed to fetch update feed from ${feedUri.host}: $e');
          body = null;
        }
        if (body == null || body.isEmpty) {
          continue;
        }
        try {
          final parsed = jsonDecode(body);
          if (parsed is Map) {
            config = parsed;
            activeFeedUrl = candidate;
            break;
          }
          _log.warning(
            'Invalid update config JSON root from ${feedUri.host}; trying fallback if available',
          );
        } catch (e) {
          _log.warning(
            'Malformed update config JSON from ${feedUri.host}: $e; trying fallback if available',
          );
        }
      }
      if (config == null) {
        return null;
      }

      String platformKey = os;
      if (os == 'android') {
        final abis = await _getAndroidSupportedAbis();
        if (abis.isNotEmpty) {
          final firstAbi = abis.first.toLowerCase();
          if (firstAbi == 'armeabi-v7a' || firstAbi == 'armeabi') {
            platformKey = 'android-armeabi-v7a';
          }
        }
      }

      if (!config.containsKey(platformKey)) {
        if (os == 'android' &&
            platformKey != 'android' &&
            config.containsKey('android')) {
          platformKey = 'android';
        } else {
          _log.info('No update config for current platform: $platformKey');
          return null;
        }
      }

      final osConfig = config[platformKey];

      if (os == 'android') {
        return await _checkAndroidUpdate(osConfig, sourceFeedUrl: activeFeedUrl);
      } else {
        return await _checkGenericUpdate(osConfig, sourceFeedUrl: activeFeedUrl);
      }
    } catch (e) {
      _log.warning('Error checking for updates: $e');
      return null;
    }
  }

  Future<UpdateInfo?> _checkAndroidUpdate(
    dynamic osConfig, {
    String? sourceFeedUrl,
  }) async {
    // A separate package may share feature flags without sharing APK updates.
    const channel = String.fromEnvironment('APP_UPDATE_CHANNEL');
    final variant = channel.isEmpty ? AppSettings().variant : channel;

    // Check if configuration exists for Android
    if (osConfig is! Map) {
      _log.info('Invalid update config format for Android');
      return null;
    }

    final selected = UpdateFeed.selectAndroid(
      osConfig,
      variant: variant,
      signatures: await _getAndroidSignatures(),
      currentBuild: await _getCurrentBuild(),
    );
    return selected == null
        ? null
        : _mapToUpdateInfo(
            selected,
            isAndroid: true,
            sourceFeedUrl: sourceFeedUrl,
          );
  }

  Future<UpdateInfo?> _checkGenericUpdate(
    dynamic osConfig, {
    String? sourceFeedUrl,
  }) async {
    if (osConfig is! Map) return null;
    final selected = UpdateFeed.selectDesktop(
      osConfig,
      variant: AppSettings().variant,
      currentBuild: await _getCurrentBuild(),
    );
    return selected == null
        ? null
        : _mapToUpdateInfo(
            selected,
            isAndroid: false,
            sourceFeedUrl: sourceFeedUrl,
          );
  }

  @visibleForTesting
  UpdateInfo? mapToUpdateInfoForTesting(
    dynamic data, {
    required bool isAndroid,
    String? sourceFeedUrl,
  }) => _mapToUpdateInfo(
    data,
    isAndroid: isAndroid,
    sourceFeedUrl: sourceFeedUrl,
  );

  @visibleForTesting
  Future<String?> fetchFeedBodyForTesting(Uri uri) => _fetchFeedBody(uri);

  UpdateInfo? _mapToUpdateInfo(
    dynamic data, {
    required bool isAndroid,
    String? sourceFeedUrl,
  }) {
    if (data is! Map) return null;
    final rawUrl = data['url'] is String ? (data['url'] as String).trim() : '';
    final rawDownloadUrl = data['download_url'] is String
        ? (data['download_url'] as String).trim()
        : null;
    final safeUrl = isTrustedUpdateUrl(rawUrl) ? rawUrl : null;
    final safeDownloadUrl =
        isTrustedUpdateUrl(rawDownloadUrl, forAndroidApk: isAndroid)
            ? rawDownloadUrl
            : null;
    final rawSha256 = data['sha256'] is String
        ? (data['sha256'] as String).trim()
        : null;
    final validSha256 =
        (rawSha256 != null &&
            RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(rawSha256))
        ? rawSha256.toLowerCase()
        : null;
    if (isAndroid) {
      // Android updates must carry both a trusted APK download URL and a valid
      // SHA-256 digest so clients never fall back to unverified sideloading.
      if (safeDownloadUrl == null || validSha256 == null) {
        _log.warning(
          'Rejected Android update entry missing trusted download_url or valid sha256',
        );
        return null;
      }
    } else if (safeUrl == null && safeDownloadUrl == null) {
      _log.warning('Rejected update entry with untrusted URL(s)');
      return null;
    }
    String? effectiveSourceFeedUrl = sourceFeedUrl;
    String? fallbackDownloadUrl;
    String? fallbackFeedUrl;
    if (isAndroid && safeDownloadUrl != null) {
      final downloadUri = Uri.tryParse(safeDownloadUrl);
      final downloadHost = downloadUri?.host.toLowerCase();
      if (downloadHost == 'github.com') {
        final feedHost = Uri.tryParse(
          sourceFeedUrl ?? configUrl,
        )?.host.toLowerCase();
        if (feedHost != 'github.com' &&
            feedHost != 'raw.githubusercontent.com' &&
            _usesDefaultOrCdnFeed) {
          effectiveSourceFeedUrl = fallbackGithubFeedUrl;
        }
      } else if (downloadUri != null && _usesDefaultOrCdnFeed) {
        final cdnHost = Uri.tryParse(CdnConfig.baseUrl)?.host.toLowerCase();
        final defaultCdnHost =
            Uri.tryParse(CdnConfig.defaultBaseUrl)?.host.toLowerCase();
        if ((downloadHost == cdnHost || downloadHost == defaultCdnHost) &&
            downloadUri.path.startsWith('/releases/download/')) {
          final derived =
              'https://github.com/wangskaa/eSIM-Matrix${downloadUri.path}';
          if (isTrustedUpdateUrl(derived, forAndroidApk: true)) {
            fallbackDownloadUrl = derived;
            fallbackFeedUrl = fallbackGithubFeedUrl;
          }
        }
      }
    }
    return UpdateInfo(
      version: data['version']?.toString() ?? 'Unknown',
      build: data['build'] is int ? data['build'] as int : 0,
      url: safeUrl ?? safeDownloadUrl!,
      downloadUrl: safeDownloadUrl,
      changelog: data['changelog'] is String ? data['changelog'] as String : null,
      sha256: validSha256,
      sourceFeedUrl: effectiveSourceFeedUrl,
      fallbackDownloadUrl: fallbackDownloadUrl,
      fallbackFeedUrl: fallbackFeedUrl,
    );
  }

  Future<int> _getCurrentBuild() async {
    final settingsBuild = int.tryParse(AppSettings().buildNumber) ?? 0;

    try {
      final packageInfo = await PackageInfo.fromPlatform();
      final packageBuild = int.tryParse(packageInfo.buildNumber);
      if (packageBuild != null && packageBuild > 0) {
        if (settingsBuild > 0 && packageBuild != settingsBuild) {
          _log.info(
            'Package build $packageBuild differs from embedded build $settingsBuild; using package build for update comparison',
          );
        }
        return packageBuild;
      }
    } catch (e) {
      _log.warning('Failed to get package build number: $e');
    }

    return settingsBuild;
  }

  Future<List<String>> _getAndroidSignatures() async {
    try {
      final Map<dynamic, dynamic>? result = await _certChannel.invokeMethod(
        'getCertificateHashes',
      );
      final List<dynamic>? sha1List = result?['sha1'];
      if (sha1List != null) {
        return sha1List.map((e) => e.toString().toUpperCase()).toList();
      }
    } catch (e) {
      _log.warning('Failed to get Android signatures: $e');
    }
    return [];
  }

  Future<List<String>> _getAndroidSupportedAbis() async {
    try {
      final List<dynamic>? result = await _certChannel.invokeMethod('getAbi');
      if (result != null) {
        return result.map((e) => e.toString()).toList();
      }
    } catch (e) {
      _log.warning('Failed to get Android ABIs: $e');
    }
    return [];
  }
}
