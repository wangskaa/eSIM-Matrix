import 'dart:io';
import 'dart:typed_data';

import '../ts43/errors.dart';
import 'ts43_entitlement_http.dart';

/// Native (dart:io) TS.43 transport. Gives full control over per-cookie
/// `Set-Cookie` parsing and raw response bytes, unlike package:http.
class _IoTransport implements Ts43Transport {
  static const Duration _defaultTimeout = Duration(seconds: 30);
  static const int _maxResponseBytes = 2 * 1024 * 1024;

  final HttpClient _client;
  final Duration _timeout;

  _IoTransport(Duration? timeout)
    : _timeout = timeout ?? _defaultTimeout,
      _client = HttpClient() {
    _client.connectionTimeout = _timeout;
  }

  @override
  Future<Ts43HttpResponse> doRaw(Ts43HttpRequest request) async {
    final uri = Uri.parse(request.url);
    final HttpClientRequest httpReq = await (request.method == Ts43Method.post
            ? _client.postUrl(uri)
            : _client.getUrl(uri))
        .timeout(_timeout);

    final HttpClientResponse resp;
    try {
      request.headers.forEach(httpReq.headers.set);
      if (request.cookies.isNotEmpty) {
        httpReq.headers.set('cookie', request.cookies.join('; '));
      }
      if (request.body != null && request.body!.isNotEmpty) {
        httpReq.add(request.body!);
      }
      resp = await httpReq.close().timeout(_timeout);
    } catch (_) {
      try {
        httpReq.abort();
      } catch (_) {}
      rethrow;
    }

    final cookies = <String>[];
    for (final c in resp.cookies) {
      cookies.add('${c.name}=${c.value}');
    }

    final builder = BytesBuilder(copy: false);
    await for (final chunk in resp.timeout(_timeout)) {
      if (builder.length + chunk.length > _maxResponseBytes) {
        try {
          final socket = await resp.detachSocket();
          socket.destroy();
        } catch (_) {}
        throw Ts43HttpError(
          statusCode: resp.statusCode,
          body: Uint8List(0),
        );
      }
      builder.add(chunk);
    }
    final bytes = builder.toBytes();

    if (resp.statusCode < 200 || resp.statusCode > 299) {
      throw Ts43HttpError(statusCode: resp.statusCode, body: bytes);
    }
    return Ts43HttpResponse(bytes, cookies);
  }

  @override
  void close() => _client.close(force: true);
}

Ts43Transport createTransport({Duration? timeout}) => _IoTransport(timeout);
