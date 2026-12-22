/// Centralized configuration for the self-hosted Cloudflare Edge CDN
/// (`esim-cdn.758777.xyz`) that accelerates operator icons, country flags, and
/// update feeds while keeping automatic fallback to upstream sources.
class CdnConfig {
  CdnConfig._();

  static const String defaultBaseUrl = 'https://esim-cdn.758777.xyz';

  /// Override at build time with `--dart-define=ESIM_CDN_BASE_URL=https://...`.
  static const String _configuredBaseUrl = String.fromEnvironment(
    'ESIM_CDN_BASE_URL',
  );

  static String get baseUrl {
    final raw = _configuredBaseUrl.trim().isEmpty
        ? defaultBaseUrl
        : _configuredBaseUrl.trim();
    return raw.replaceAll(RegExp(r'/+$'), '');
  }

  static String get updateFeedUrl => '$baseUrl/update_feed.json';
  static String get flagBaseUrl => '$baseUrl/flags';
}
