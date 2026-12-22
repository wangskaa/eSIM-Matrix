import 'dart:convert';
import 'dart:async';
import 'dart:typed_data' show BytesBuilder;
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:flutter/foundation.dart';
import '../settings/app_settings.dart';
import 'database_service.dart';
import 'operator_icon_source.dart';

typedef OperatorIconUrlResolver =
    Future<String?> Function({
      required String mcc,
      required String mnc,
      String? gid1,
      String? gid2,
      String? profileName,
      String? serviceProviderName,
    });

typedef _DownloadedIcon = ({String base64, Uint8List bytes});

class OperatorIconService {
  static final Logger _log = Logger('OperatorIconService');
  static final OperatorIconService _instance = OperatorIconService._internal();
  factory OperatorIconService() => _instance;
  OperatorIconService._internal()
    : _database = DatabaseService(),
      _httpClient = null,
      _iconUrlResolver = null;

  @visibleForTesting
  OperatorIconService.withDatabase(
    this._database, {
    http.Client? httpClient,
    OperatorIconUrlResolver? iconUrlResolver,
  }) : _httpClient = httpClient,
       _iconUrlResolver = iconUrlResolver;

  final DatabaseService _database;
  final http.Client? _httpClient;
  final OperatorIconUrlResolver? _iconUrlResolver;

  final Map<String, String?> _memoryCache = {};
  final Map<String, Future<String?>> _pendingLoads = {};
  final Map<String, Uint8List> _decodedBytesCache = {};
  Timer? _notifyTimer;
  // Notifier to trigger UI updates when icons are downloaded
  final ValueNotifier<int> iconUpdateNotifier = ValueNotifier<int>(0);

  String? getIconFromMemory({
    required String mcc,
    required String mnc,
    String? gid1,
    String? gid2,
  }) {
    final cacheKey = _getCacheKey(mcc, mnc, gid1, gid2);
    return _memoryCache[cacheKey];
  }

  bool hasCachedIcon({
    required String mcc,
    required String mnc,
    String? gid1,
    String? gid2,
  }) => _memoryCache.containsKey(_getCacheKey(mcc, mnc, gid1, gid2));

  Uint8List? getDecodedIconBytesFromMemory({
    required String mcc,
    required String mnc,
    String? gid1,
    String? gid2,
  }) {
    final cacheKey = _getCacheKey(mcc, mnc, gid1, gid2);
    final encoded = _memoryCache[cacheKey];
    if (encoded == null || encoded.isEmpty) return null;
    return _decodeAndCacheBytes(cacheKey, encoded);
  }

  Future<String?> getIcon({
    required String mcc,
    required String mnc,
    String? gid1,
    String? gid2,
  }) async {
    final cacheKey = _getCacheKey(mcc, mnc, gid1, gid2);

    // Check memory cache first
    if (_memoryCache.containsKey(cacheKey)) {
      return _memoryCache[cacheKey];
    }

    final pending = _pendingLoads[cacheKey];
    if (pending != null) return pending;

    final load = _loadIcon(cacheKey, mcc, mnc, gid1, gid2);
    _pendingLoads[cacheKey] = load;
    return load;
  }

  Future<String?> _loadIcon(
    String cacheKey,
    String mcc,
    String mnc,
    String? gid1,
    String? gid2,
  ) async {
    try {
      final dbImage = await _database.getOperatorIcon(
        mcc: mcc,
        mnc: mnc,
        gid1: gid1,
        gid2: gid2,
      );
      // Cache misses too, so a card scrolling back into view does not repeat the same query.
      _memoryCache[cacheKey] = dbImage;
      return dbImage;
    } finally {
      _pendingLoads.remove(cacheKey);
    }
  }

  String _getCacheKey(String mcc, String mnc, String? gid1, String? gid2) {
    // Normalize nulls/empties for internal cache key consistency with DB
    return "$mcc-$mnc-${gid1 ?? ""}-${gid2 ?? ""}";
  }

  Future<void> fetchMissingIcons(List<Map<String, dynamic>> operators) async {
    if (!AppSettings().useNekokoIcons) {
      return;
    }

    final List<Map<String, dynamic>> missing = [];
    for (final op in operators) {
      final mcc = op['mcc']?.toString();
      final mnc = op['mnc']?.toString();
      if (mcc == null || mnc == null) continue;

      final gid1 = op['gid1']?.toString();
      final gid2 = op['gid2']?.toString();

      final existing = await getIcon(
        mcc: mcc,
        mnc: mnc,
        gid1: gid1,
        gid2: gid2,
      );
      if (existing == null) {
        missing.add({
          'mcc': mcc,
          'mnc': mnc,
          'gid1': gid1,
          'gid2': gid2,
          'profileName': op['profileName'],
          'serviceProviderName': op['serviceProviderName'],
        });
      }
    }

    if (missing.isEmpty) return;

    try {
      _log.info(
        "Resolving ${missing.length} missing operator icons from operator-icons...",
      );

      final resolveUrl =
          _iconUrlResolver ?? OperatorIconSource().resolveIconUrl;
      for (final op in missing) {
        final mcc = op['mcc']?.toString();
        final mnc = op['mnc']?.toString();
        if (mcc == null || mnc == null) continue;

        final gid1 = op['gid1']?.toString();
        final gid2 = op['gid2']?.toString();
        final imageUrl = await resolveUrl(
          mcc: mcc,
          mnc: mnc,
          gid1: gid1,
          gid2: gid2,
          profileName: op['profileName']?.toString(),
          serviceProviderName: op['serviceProviderName']?.toString(),
        );

        if (imageUrl != null && imageUrl.isNotEmpty) {
          // Download each icon in background without awaiting
          unawaited(_downloadAndCacheIcon(mcc, mnc, gid1, gid2, imageUrl));
        } else {
          _log.info("No icon available for $mcc-$mnc");
        }
      }
    } catch (e) {
      _log.severe("Error fetching operator icons: $e");
    }
  }

  static const int maxIconBytes = 256 * 1024;
  static const int _maxUrlCacheEntries = 64;

  final Map<String, Future<_DownloadedIcon?>> _pendingDownloads = {};
  final Map<String, _DownloadedIcon> _downloadedIconsByUrl = {};
  final Map<String, Future<void>> _pendingCacheTasks = {};

  /// Downloads and caches an operator icon in the background
  Future<void> _downloadAndCacheIcon(
    String mcc,
    String mnc,
    String? gid1,
    String? gid2,
    String imageUrl,
  ) {
    final cacheKey = _getCacheKey(mcc, mnc, gid1, gid2);
    final cached = _memoryCache[cacheKey];
    if (cached != null && cached.isNotEmpty) return Future<void>.value();

    final existingTask = _pendingCacheTasks[cacheKey];
    if (existingTask != null) return existingTask;

    final task = _downloadAndCacheIconForKey(
      cacheKey: cacheKey,
      mcc: mcc,
      mnc: mnc,
      gid1: gid1,
      gid2: gid2,
      imageUrl: imageUrl,
    );
    _pendingCacheTasks[cacheKey] = task;
    return task;
  }

  Future<void> _downloadAndCacheIconForKey({
    required String cacheKey,
    required String mcc,
    required String mnc,
    String? gid1,
    String? gid2,
    required String imageUrl,
  }) async {
    try {
      final downloaded = await _downloadIconImage(imageUrl);
      if (downloaded == null) return;
      await _saveDownloadedIcon(
        cacheKey: cacheKey,
        mcc: mcc,
        mnc: mnc,
        gid1: gid1,
        gid2: gid2,
        downloaded: downloaded,
      );
    } finally {
      _pendingCacheTasks.remove(cacheKey);
    }
  }

  void _cacheDownloadedIcon(String url, _DownloadedIcon downloaded) {
    if (_downloadedIconsByUrl.length >= _maxUrlCacheEntries &&
        !_downloadedIconsByUrl.containsKey(url)) {
      _downloadedIconsByUrl.remove(_downloadedIconsByUrl.keys.first);
    }
    _downloadedIconsByUrl[url] = downloaded;
  }

  Future<_DownloadedIcon?> _downloadIconImage(String imageUrl) {
    final cached = _downloadedIconsByUrl[imageUrl];
    if (cached != null) return Future<_DownloadedIcon?>.value(cached);

    final pending = _pendingDownloads[imageUrl];
    if (pending != null) return pending;

    late final Future<_DownloadedIcon?> download;
    download = _downloadWithFallback(imageUrl).whenComplete(() {
      if (identical(_pendingDownloads[imageUrl], download)) {
        _pendingDownloads.remove(imageUrl);
      }
    });
    _pendingDownloads[imageUrl] = download;
    return download;
  }

  Future<_DownloadedIcon?> _downloadWithFallback(String imageUrl) async {
    final primary = await _performIconDownload(imageUrl);
    if (primary != null) return primary;
    final primaryPrefix = '${OperatorIconSource.baseUrl}/icons/';
    if (OperatorIconSource.baseUrl != OperatorIconSource.fallbackBaseUrl &&
        imageUrl.startsWith(primaryPrefix)) {
      final fallbackUrl =
          '${OperatorIconSource.fallbackBaseUrl}/icons/${imageUrl.substring(primaryPrefix.length)}';
      final cachedFallback = _downloadedIconsByUrl[fallbackUrl];
      if (cachedFallback != null) {
        _cacheDownloadedIcon(imageUrl, cachedFallback);
        return cachedFallback;
      }
      final fallback = await _performIconDownload(fallbackUrl);
      if (fallback != null) {
        _cacheDownloadedIcon(imageUrl, fallback);
      }
      return fallback;
    }
    return null;
  }

  static const int _maxIconRedirects = 3;

  static bool _hasPngSignature(Uint8List bytes) =>
      bytes.length >= 4 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47;

  static bool _isPrivateOrLocalHost(String rawHost) {
    final host = rawHost
        .trim()
        .toLowerCase()
        .replaceFirst(RegExp(r'^\[|\]$'), '');
    if (host.isEmpty ||
        host == 'localhost' ||
        host.endsWith('.localhost') ||
        host.endsWith('.local') ||
        host == '::' ||
        host == '::1' ||
        host == '0:0:0:0:0:0:0:0' ||
        host == '0:0:0:0:0:0:0:1') {
      return true;
    }
    if (host.contains(':')) {
      // IPv6 private/link-local/unspecified/IPv4-mapped ranges (only check when IPv6,
      // so public domains starting with "fc"/"fd" like fdroid.org are not blocked).
      if (host.startsWith('fe80:') ||
          host.startsWith('fe9') ||
          host.startsWith('fea') ||
          host.startsWith('feb') ||
          host.startsWith('fc') ||
          host.startsWith('fd')) {
        return true;
      }
      if (host.startsWith('::ffff:')) {
        final mapped = host.substring(7);
        if (_isPrivateIPv4(mapped)) return true;
        // Hex-encoded IPv4-mapped IPv6 (e.g. ::ffff:7f00:1)
        final hexParts = mapped.split(':');
        if (hexParts.length == 2) {
          final hi = int.tryParse(hexParts[0], radix: 16);
          final lo = int.tryParse(hexParts[1], radix: 16);
          if (hi != null && lo != null) {
            final dotted = '${(hi >> 8) & 0xFF}.${hi & 0xFF}.${(lo >> 8) & 0xFF}.${lo & 0xFF}';
            if (_isPrivateIPv4(dotted)) return true;
          }
        }
      }
      return false;
    }
    return _isPrivateIPv4(host);
  }

  static bool _isPrivateIPv4(String host) {
    final parts = host.split('.');
    if (parts.length == 4) {
      final octets = parts.map(int.tryParse).toList(growable: false);
      if (octets.every((o) => o != null && o >= 0 && o <= 255)) {
        final a = octets[0]!;
        final b = octets[1]!;
        if (a == 0 ||
            a == 10 ||
            a == 127 ||
            (a == 100 && b >= 64 && b <= 127) ||
            (a == 169 && b == 254) ||
            (a == 172 && b >= 16 && b <= 31) ||
            (a == 192 && b == 168)) {
          return true;
        }
      }
    }
    return false;
  }

  static bool _isAllowedIconHopUri(Uri? uri, {String? expectedHost}) {
    if (uri == null ||
        uri.scheme.toLowerCase() != 'https' ||
        !uri.hasAuthority ||
        uri.userInfo.isNotEmpty ||
        uri.toString().contains('\\') ||
        uri.pathSegments.any((s) => s == '..' || s == '.')) {
      return false;
    }
    final host = uri.host.toLowerCase();
    if (_isPrivateOrLocalHost(host)) return false;
    if (expectedHost != null && host != expectedHost) return false;
    return true;
  }

  Future<_DownloadedIcon?> _performIconDownload(String imageUrl) async {
    final uri = Uri.tryParse(imageUrl);
    if (!_isAllowedIconHopUri(uri)) {
      _log.warning('Rejected non-HTTPS or invalid operator icon URL: $imageUrl');
      return null;
    }
    final initialHost = uri!.host.toLowerCase();
    http.Client? tempClient;
    try {
      _log.info("Downloading icon from: $imageUrl");
      final client = _httpClient ?? (tempClient = http.Client());
      var currentUri = uri;
      var hops = 0;
      late final http.StreamedResponse streamed;
      while (true) {
        if (!_isAllowedIconHopUri(currentUri, expectedHost: initialHost)) {
          _log.warning(
            'Rejected untrusted operator icon redirect target: $currentUri',
          );
          return null;
        }
        final req = http.Request('GET', currentUri)..followRedirects = false;
        final resp = await client
            .send(req)
            .timeout(const Duration(seconds: 12));
        final code = resp.statusCode;
        if (code >= 300 && code < 400) {
          final location = resp.headers['location']?.trim();
          await resp.stream
              .drain<void>()
              .timeout(const Duration(seconds: 5))
              .catchError((Object _) {});
          if (location == null || location.isEmpty) {
            _log.warning('Operator icon HTTP $code without Location: $currentUri');
            return null;
          }
          if (++hops > _maxIconRedirects) {
            _log.warning('Operator icon exceeded $_maxIconRedirects redirects: $imageUrl');
            return null;
          }
          currentUri = currentUri.resolve(location);
          continue;
        }
        streamed = resp;
        break;
      }

      if (streamed.statusCode == 200) {
        final contentLength = streamed.contentLength;
        if (contentLength != null && contentLength > maxIconBytes) {
          unawaited(
            streamed.stream.listen(null).cancel().catchError((Object _) {}),
          );
          _log.warning(
            'Rejected oversized operator icon ($contentLength bytes): $imageUrl',
          );
          return null;
        }
        final builder = BytesBuilder(copy: false);
        await for (final chunk in streamed.stream.timeout(
          const Duration(seconds: 12),
        )) {
          if (builder.length + chunk.length > maxIconBytes) {
            _log.warning(
              'Operator icon stream exceeded $maxIconBytes bytes: $imageUrl',
            );
            return null;
          }
          builder.add(chunk);
        }
        final bytes = builder.takeBytes();
        if (!_hasPngSignature(bytes)) {
          _log.warning('Rejected non-PNG operator icon payload: $imageUrl');
          return null;
        }
        final base64Image = base64Encode(bytes);
        final downloaded = (base64: base64Image, bytes: bytes);
        _cacheDownloadedIcon(imageUrl, downloaded);
        return downloaded;
      }
      await streamed.stream
          .drain<void>()
          .timeout(const Duration(seconds: 5))
          .catchError((Object _) {});
      _log.warning(
        "Failed to download icon from $imageUrl: ${streamed.statusCode}",
      );
      return null;
    } catch (e) {
      _log.severe("Error downloading icon from $imageUrl: $e");
      return null;
    } finally {
      tempClient?.close();
    }
  }

  Future<void> _saveDownloadedIcon({
    required String cacheKey,
    required String mcc,
    required String mnc,
    String? gid1,
    String? gid2,
    required _DownloadedIcon downloaded,
  }) async {
    try {
      await _database.saveOperatorIcon(
        mcc: mcc,
        mnc: mnc,
        gid1: gid1,
        gid2: gid2,
        image: downloaded.base64,
      );
      _log.info(
        "Successfully cached icon for $mcc-$mnc (${downloaded.bytes.length} bytes)",
      );
    } catch (dbError) {
      _log.severe(
        "Failed to save icon to database for $mcc-$mnc: $dbError",
      );
    }
    _memoryCache[cacheKey] = downloaded.base64;
    if (downloaded.base64.isNotEmpty) {
      _decodedBytesCache[cacheKey] = downloaded.bytes;
    } else {
      _decodedBytesCache.remove(cacheKey);
    }
    // Notify UI to update with debouncing to avoid excessive rebuilds
    _triggerNotify();
  }

  @visibleForTesting
  Future<void> waitForPendingDownloads() async {
    while (_pendingCacheTasks.isNotEmpty) {
      await Future.wait(_pendingCacheTasks.values.toList());
    }
  }

  /// Clears the in-memory icon cache
  void clearMemoryCache() {
    _memoryCache.clear();
    _pendingLoads.clear();
    _decodedBytesCache.clear();
    _downloadedIconsByUrl.clear();
    _triggerNotify();
    _log.info("Memory cache cleared");
  }

  Uint8List? _decodeAndCacheBytes(String cacheKey, String encoded) {
    final cached = _decodedBytesCache[cacheKey];
    if (cached != null) return cached;
    try {
      final bytes = base64Decode(encoded);
      _decodedBytesCache[cacheKey] = bytes;
      return bytes;
    } catch (_) {
      return null;
    }
  }

  void _triggerNotify() {
    _notifyTimer?.cancel();
    _notifyTimer = Timer(const Duration(milliseconds: 200), () {
      iconUpdateNotifier.value++;
    });
  }
}
