import 'dart:convert';
import 'dart:async';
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

  Future<_DownloadedIcon?> _downloadIconImage(String imageUrl) {
    final cached = _downloadedIconsByUrl[imageUrl];
    if (cached != null) return Future<_DownloadedIcon?>.value(cached);

    final pending = _pendingDownloads[imageUrl];
    if (pending != null) return pending;

    final download = _performIconDownload(imageUrl);
    _pendingDownloads[imageUrl] = download;
    return download;
  }

  Future<_DownloadedIcon?> _performIconDownload(String imageUrl) async {
    try {
      _log.info("Downloading icon from: $imageUrl");
      final client = _httpClient;
      final imageResponse =
          await (client != null
                  ? client.get(Uri.parse(imageUrl))
                  : http.get(Uri.parse(imageUrl)))
              .timeout(const Duration(seconds: 12));

      if (imageResponse.statusCode == 200) {
        final bytes = imageResponse.bodyBytes;
        final base64Image = base64Encode(bytes);
        final downloaded = (base64: base64Image, bytes: bytes);
        _downloadedIconsByUrl[imageUrl] = downloaded;
        return downloaded;
      }
      _log.warning(
        "Failed to download icon from $imageUrl: ${imageResponse.statusCode}",
      );
      return null;
    } catch (e) {
      _log.severe("Error downloading icon from $imageUrl: $e");
      return null;
    } finally {
      _pendingDownloads.remove(imageUrl);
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
