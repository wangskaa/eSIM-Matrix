import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:logging/logging.dart';

/// Information about a single proxy node or group reported by Clash / Mihomo / sing-box.
class ProxyNodeInfo {
  const ProxyNodeInfo({
    required this.name,
    required this.type,
    this.udp = true,
    this.delay,
  });

  final String name;
  final String type;
  final bool udp;
  final int? delay;

  factory ProxyNodeInfo.fromJson(String name, Map<String, dynamic> json) {
    int? lastDelay;
    final history = json['history'];
    if (history is List && history.isNotEmpty) {
      final last = history.last;
      if (last is Map && last['delay'] is num) {
        lastDelay = (last['delay'] as num).toInt();
      }
    }
    return ProxyNodeInfo(
      name: name,
      type: json['type'] as String? ?? 'Unknown',
      udp: json['udp'] as bool? ?? true,
      delay: lastDelay,
    );
  }

  Map<String, dynamic> toJson() => {
    'name': name,
    'type': type,
    'udp': udp,
    if (delay != null) 'delay': delay,
  };
}

/// Information about a proxy group (Selector / URLTest / Fallback).
class ProxyGroupInfo {
  const ProxyGroupInfo({
    required this.name,
    required this.type,
    required this.now,
    required this.all,
  });

  final String name;
  final String type;
  final String now;
  final List<String> all;

  bool get isSelector => type.toLowerCase() == 'selector';

  factory ProxyGroupInfo.fromJson(String name, Map<String, dynamic> json) {
    final allList = (json['all'] as List<dynamic>?)
            ?.map((e) => e.toString())
            .toList(growable: false) ??
        const <String>[];
    return ProxyGroupInfo(
      name: name,
      type: json['type'] as String? ?? 'Selector',
      now: json['now'] as String? ?? '',
      all: allList,
    );
  }

  Map<String, dynamic> toJson() => {
    'name': name,
    'type': type,
    'now': now,
    'all': all,
  };
}

/// Snapshot of the active proxy node prior to a profile switch.
class ProxySnapshot {
  const ProxySnapshot({
    required this.group,
    required this.node,
    required this.timestamp,
  });

  final String group;
  final String node;
  final DateTime timestamp;

  Map<String, dynamic> toJson() => {
    'group': group,
    'node': node,
    'timestamp': timestamp.toIso8601String(),
  };

  factory ProxySnapshot.fromJson(Map<String, dynamic> json) => ProxySnapshot(
    group: json['group'] as String? ?? 'GLOBAL',
    node: json['node'] as String? ?? '',
    timestamp: DateTime.tryParse(json['timestamp'] as String? ?? '') ??
        DateTime.now(),
  );
}

/// Result of a node switch or restore attempt.
class ProxySwitchResult {
  const ProxySwitchResult({
    required this.success,
    required this.group,
    this.previousNode,
    this.currentNode,
    this.error,
  });

  final bool success;
  final String group;
  final String? previousNode;
  final String? currentNode;
  final String? error;

  Map<String, dynamic> toJson() => {
    'success': success,
    'group': group,
    if (previousNode != null) 'previousNode': previousNode,
    if (currentNode != null) 'currentNode': currentNode,
    if (error != null) 'error': error,
  };
}

/// Headless client for Clash / Mihomo (FlClash) / sing-box External Controller.
class ProxyLinkageService {
  ProxyLinkageService({
    String controllerUrl = 'http://127.0.0.1:9090',
    String? secret,
    Duration timeout = const Duration(seconds: 3),
    HttpClient Function()? clientFactory,
  })  : _controllerUrl = _normalizeUrl(controllerUrl),
        _secret = secret?.trim().isEmpty == true ? null : secret?.trim(),
        _timeout = timeout,
        _clientFactory = clientFactory ?? HttpClient.new;

  static final Logger _log = Logger('ProxyLinkageService');
  static const int maxControllerResponseBytes = 2 * 1024 * 1024;

  String _controllerUrl;
  String? _secret;
  Duration _timeout;
  final HttpClient Function() _clientFactory;
  HttpClient? _client;

  String get controllerUrl => _controllerUrl;
  String? get secret => _secret;

  static const Object _absent = Object();

  void updateConfig({
    String? controllerUrl,
    Object? secret = _absent,
    Duration? timeout,
  }) {
    if (controllerUrl != null && controllerUrl.isNotEmpty) {
      _controllerUrl = _normalizeUrl(controllerUrl);
    }
    if (!identical(secret, _absent)) {
      final secretStr = secret as String?;
      _secret = (secretStr == null || secretStr.trim().isEmpty)
          ? null
          : secretStr.trim();
    }
    if (timeout != null) {
      _timeout = timeout;
    }
    if (_client != null && timeout != null) {
      _client!.connectionTimeout = _timeout;
    }
  }

  static String normalizeControllerUrl(String raw) => _normalizeUrl(raw);

  /// Whether [raw] points strictly to a local loopback Clash/Mihomo/sing-box
  /// External Controller (`127.0.0.0/8`, `::1`, or `localhost`) with no path,
  /// query, fragment, or userInfo components.
  static bool isLoopbackControllerUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty ||
        trimmed.contains('\\') ||
        trimmed.contains('?') ||
        trimmed.contains('#') ||
        trimmed.contains('\r') ||
        trimmed.contains('\n')) {
      return false;
    }
    final uri = Uri.tryParse(_normalizeUrl(trimmed));
    if (uri == null ||
        !uri.hasAuthority ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      return false;
    }
    if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) {
      return false;
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return false;
    var host = uri.host.toLowerCase();
    if (host.startsWith('[') && host.endsWith(']')) {
      host = host.substring(1, host.length - 1);
    }
    if (host == 'localhost' || host == '::1' || host == '0:0:0:0:0:0:0:1') {
      return true;
    }
    return RegExp(
      r'^127(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}$',
    ).hasMatch(host);
  }

  static String _normalizeUrl(String raw) {
    var url = raw.trim();
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      url = 'http://$url';
    }
    while (url.endsWith('/')) {
      url = url.substring(0, url.length - 1);
    }
    return url;
  }

  Uri _endpoint(String path) {
    final cleanPath = path.startsWith('/') ? path : '/$path';
    return Uri.parse('$_controllerUrl$cleanPath');
  }

  Future<HttpClientRequest> _prepareRequest(
    String method,
    String path, {
    String? body,
  }) async {
    if (!isLoopbackControllerUrl(_controllerUrl)) {
      throw const SocketException('non_loopback_controller_blocked');
    }
    if (_secret != null &&
        (_secret!.contains('\r') || _secret!.contains('\n'))) {
      throw const FormatException('invalid_controller_secret');
    }
    final client = _client ??= (_clientFactory()
      ..connectionTimeout = _timeout
      ..findProxy = (_) => 'DIRECT');
    final uri = _endpoint(path);
    final request = await client.openUrl(method, uri).timeout(_timeout);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    if (_secret != null && _secret!.isNotEmpty) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_secret');
    }
    if (body != null) {
      request.headers.set(HttpHeaders.contentTypeHeader, 'application/json; charset=utf-8');
      final encoded = utf8.encode(body);
      request.contentLength = encoded.length;
      request.add(encoded);
    }
    return request;
  }

  Future<String> _readBoundedUtf8(
    HttpClientResponse response,
    Duration timeout,
  ) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(timeout)) {
      if (builder.length + chunk.length > maxControllerResponseBytes) {
        try {
          final socket = await response.detachSocket();
          socket.destroy();
        } catch (_) {}
        throw const HttpException('controller_response_too_large');
      }
      builder.add(chunk);
    }
    return utf8.decode(builder.takeBytes());
  }

  Future<HttpClientResponse> _closeWithTimeout(
    HttpClientRequest req,
    Duration timeout,
  ) async {
    try {
      return await req.close().timeout(timeout);
    } catch (e) {
      try {
        req.abort(e);
      } catch (_) {}
      rethrow;
    }
  }

  /// Tests connectivity with the external controller.
  Future<({bool alive, String? version, String? error})> testConnection() async {
    try {
      final req = await _prepareRequest('GET', '/version');
      final res = await _closeWithTimeout(req, _timeout);
      final bodyStr = await _readBoundedUtf8(res, _timeout);
      if (res.statusCode == HttpStatus.ok) {
        try {
          final json = jsonDecode(bodyStr) as Map<String, dynamic>;
          final version = json['version']?.toString() ?? 'ok';
          return (alive: true, version: version, error: null);
        } catch (_) {
          return (alive: true, version: 'connected', error: null);
        }
      } else if (res.statusCode == HttpStatus.unauthorized) {
        return (alive: false, version: null, error: 'unauthorized_secret');
      } else {
        return (alive: false, version: null, error: 'http_${res.statusCode}');
      }
    } catch (e) {
      _log.fine('ProxyLinkage testConnection error: $e');
      return (alive: false, version: null, error: e.toString());
    }
  }

  /// Lists all proxy groups and nodes from the controller.
  Future<Map<String, dynamic>?> getProxiesRaw() async {
    try {
      final req = await _prepareRequest('GET', '/proxies');
      final res = await _closeWithTimeout(req, _timeout);
      if (res.statusCode != HttpStatus.ok) {
        await res.drain<void>().timeout(_timeout);
        _log.warning('GET /proxies returned ${res.statusCode}');
        return null;
      }
      final bodyStr = await _readBoundedUtf8(res, _timeout);
      final json = jsonDecode(bodyStr);
      if (json is Map<String, dynamic> && json['proxies'] is Map) {
        return json['proxies'] as Map<String, dynamic>;
      }
      return null;
    } catch (e) {
      _log.fine('getProxiesRaw failed: $e');
      return null;
    }
  }

  /// Returns all available selector groups (e.g. `GLOBAL`, `PROXY`, `🚀 节点选择`).
  Future<List<ProxyGroupInfo>> getSelectorGroups() async {
    final proxies = await getProxiesRaw();
    if (proxies == null) return const <ProxyGroupInfo>[];
    final groups = <ProxyGroupInfo>[];
    for (final entry in proxies.entries) {
      final val = entry.value;
      if (val is Map<String, dynamic>) {
        final type = val['type']?.toString().toLowerCase() ?? '';
        if (type == 'selector') {
          groups.add(ProxyGroupInfo.fromJson(entry.key, val));
        }
      }
    }
    return groups;
  }

  static String _encodeProxySegment(String name) {
    if (name.isEmpty || name == '.' || name == '..') {
      throw const FormatException('invalid_proxy_segment');
    }
    return Uri.encodeComponent(name);
  }

  /// Retrieves a specific group info.
  Future<ProxyGroupInfo?> getGroup(String groupName) async {
    try {
      final req = await _prepareRequest('GET', '/proxies/${_encodeProxySegment(groupName)}');
      final res = await _closeWithTimeout(req, _timeout);
      if (res.statusCode != HttpStatus.ok) {
        await res.drain<void>().timeout(_timeout);
        return null;
      }
      final bodyStr = await _readBoundedUtf8(res, _timeout);
      final json = jsonDecode(bodyStr);
      if (json is Map<String, dynamic>) {
        return ProxyGroupInfo.fromJson(groupName, json);
      }
      return null;
    } catch (e) {
      _log.fine('getGroup $groupName failed: $e');
      return null;
    }
  }

  /// Gets currently selected active node in [groupName].
  Future<String?> getCurrentNode(String groupName) async {
    final group = await getGroup(groupName);
    return group?.now;
  }

  /// Lists the nodes that [groupName] can actually switch to.
  ///
  /// The controller's `/proxies` map holds every node in the profile, but a
  /// selector only accepts the names in its own `all` list. Showing the whole
  /// map, as this used to, put nodes on screen that the controller rejects and
  /// hid nothing useful: the group is the authority on what is switchable.
  ///
  /// A name in `all` that `/proxies` does not describe (a nested group the
  /// controller omits, say) is still listed, with an unknown type and no delay,
  /// because it can be selected.
  Future<List<ProxyNodeInfo>> listGroupNodes(String groupName) async {
    if (groupName.isEmpty) return const <ProxyNodeInfo>[];
    final group = await getGroup(groupName);
    if (group == null || group.all.isEmpty) return const <ProxyNodeInfo>[];
    final proxies = await getProxiesRaw();
    return group.all.map((name) {
      final raw = proxies?[name];
      if (raw is Map<String, dynamic>) {
        return ProxyNodeInfo.fromJson(name, raw);
      }
      return ProxyNodeInfo(name: name, type: 'Unknown');
    }).toList(growable: false);
  }

  /// Asks the controller to re-measure one node's delay.
  ///
  /// Returns the measured milliseconds, or null when the probe failed (the
  /// controller answers 408 for a timeout, which is a normal result here).
  Future<int?> measureDelay(
    String nodeName, {
    String url = 'http://www.gstatic.com/generate_204',
    Duration timeout = const Duration(seconds: 5),
  }) async {
    try {
      final path = '/proxies/${_encodeProxySegment(nodeName)}/delay'
          '?url=${Uri.encodeComponent(url)}'
          '&timeout=${timeout.inMilliseconds}';
      final req = await _prepareRequest('GET', path);
      final res = await _closeWithTimeout(req, timeout + const Duration(seconds: 2));
      final bodyStr = await _readBoundedUtf8(res, timeout);
      final json = jsonDecode(bodyStr);
      if (json is Map<String, dynamic> && json['delay'] is num) {
        return (json['delay'] as num).toInt();
      }
      return null;
    } catch (e) {
      _log.fine('measureDelay $nodeName failed: $e');
      return null;
    }
  }

  /// Takes a snapshot of the current node in [groupName].
  Future<ProxySnapshot?> snapshot(String groupName) async {
    final current = await getCurrentNode(groupName);
    if (current == null || current.isEmpty) return null;
    return ProxySnapshot(
      group: groupName,
      node: current,
      timestamp: DateTime.now(),
    );
  }

  /// Switches [groupName] to [nodeName].
  Future<ProxySwitchResult> selectNode(String groupName, String nodeName) async {
    if (groupName.isEmpty || nodeName.isEmpty) {
      return ProxySwitchResult(
        success: false,
        group: groupName,
        error: 'invalid_arguments',
      );
    }
    try {
      final prevNode = await getCurrentNode(groupName);
      if (prevNode == nodeName) {
        return ProxySwitchResult(
          success: true,
          group: groupName,
          previousNode: prevNode,
          currentNode: nodeName,
        );
      }
      final payload = jsonEncode({'name': nodeName});
      final req = await _prepareRequest(
        'PUT',
        '/proxies/${_encodeProxySegment(groupName)}',
        body: payload,
      );
      final res = await _closeWithTimeout(req, _timeout);
      // Clash external controller returns 204 No Content on success
      if (res.statusCode == HttpStatus.noContent || res.statusCode == HttpStatus.ok) {
        await res.drain<void>().catchError((Object _) {});
        _log.info('Proxy group [$groupName] switched: $prevNode -> $nodeName');
        return ProxySwitchResult(
          success: true,
          group: groupName,
          previousNode: prevNode,
          currentNode: nodeName,
        );
      } else {
        final errBody = await _readBoundedUtf8(res, _timeout).catchError((_) => '');
        _log.warning('Failed to select node $nodeName in $groupName: ${res.statusCode} $errBody');
        return ProxySwitchResult(
          success: false,
          group: groupName,
          previousNode: prevNode,
          error: 'http_${res.statusCode}',
        );
      }
    } catch (e) {
      _log.warning('selectNode exception: $e');
      return ProxySwitchResult(
        success: false,
        group: groupName,
        error: e.toString(),
      );
    }
  }

  /// Restores [snapshot] back to its original node.
  Future<ProxySwitchResult> restore(ProxySnapshot snapshot) async {
    _log.info('Restoring proxy snapshot for group [${snapshot.group}] to [${snapshot.node}]');
    return selectNode(snapshot.group, snapshot.node);
  }

  void close() {
    _client?.close(force: true);
    _client = null;
  }
}
