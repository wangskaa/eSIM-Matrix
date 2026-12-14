import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nlpa2/services/network_status_service.dart';
import 'package:nlpa2/services/proxy_linkage_service.dart';
import 'package:nlpa2/services/remote_gateway_service.dart';
import 'package:nlpa2/services/remote_profile_controller.dart';
import 'package:nlpa2/services/sms_relay_service.dart';
import 'package:nlpa2/services/vowifi_platform_service.dart';
import 'package:nlpa2/settings/app_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _token = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'; // 43 chars

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // The REST listener is a real socket; the test HTTP client must not be the
  // flutter_test override that answers 400 to everything.
  setUpAll(() {
    HttpOverrides.global = null;
  });

  group('Remote gateway REST surface', () {
    late _Profiles profiles;
    late _Relay relay;
    late RemoteGatewayService service;
    late HttpClient client;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await AppSettings().setDataGuardEnabled(true);
      await AppSettings().setProxyLinkageEnabled(false);
      profiles = _Profiles();
      relay = _Relay();
      service = RemoteGatewayService(
        smsRelay: relay,
        profiles: profiles,
        bindAddress: InternetAddress.loopbackIPv4,
      );
      client = HttpClient();
      await service.start();
      await Future<void>.delayed(const Duration(milliseconds: 120));
    });

    tearDown(() async {
      client.close(force: true);
      await service.stop();
    });

    Future<HttpClientResponse> get(String path, {bool auth = true}) async {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${RemoteGatewayService.port}$path'),
      );
      if (auth) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      }
      return request.close();
    }

    Future<({int status, Object? body})> post(
      String path, {
      Map<String, Object?>? payload,
      bool auth = true,
    }) async {
      final request = await client.postUrl(
        Uri.parse('http://127.0.0.1:${RemoteGatewayService.port}$path'),
      );
      if (auth) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      }
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(payload ?? const <String, Object?>{}));
      final response = await request.close();
      final text = await response.transform(utf8.decoder).join();
      return (
        status: response.statusCode,
        body: text.isEmpty ? null : jsonDecode(text),
      );
    }

    test('dashboard root is served as HTML without a token', () async {
      final response = await get('/', auth: false);
      final body = await response.transform(utf8.decoder).join();
      expect(response.statusCode, HttpStatus.ok);
      expect(response.headers.contentType?.mimeType, 'text/html');
      expect(response.headers.value('x-frame-options'), 'DENY');
      expect(response.headers.value('x-content-type-options'), 'nosniff');
      expect(
        response.headers.value('content-security-policy'),
        contains("frame-ancestors 'none'"),
      );
      // The console is useless if the token gate or the data-guard panel is
      // missing, so both are asserted as part of the served document.
      expect(body, contains('id="login"'));
      expect(body, contains('id="guardBox"'));
      expect(body, contains('/api/v1/dashboard'));
      expect(body, contains('pendingDeleteToken'));
      expect(body, contains('pendingDeleteProfileId'));
      expect(body, contains('pendingDeleteTargetLabel'));
      expect(body, contains('deleteReqSeq'));
      expect(body, contains('aDeleteHint'));
      expect(body, contains('delete_target_mismatch'));
      expect(body, contains('profileIdOf'));
      expect(body, contains('profileTargetChanged'));
      expect(body, isNot(contains("{reader:'2'}")));
      expect(body, isNot(contains('<option value="\'+(i+1)+\'">')));
    });

    test('dashboard endpoint rejects a missing token', () async {
      final response = await get('/api/v1/dashboard', auth: false);
      expect(response.statusCode, HttpStatus.unauthorized);
      await response.drain<void>();
    });

    test('dashboard endpoint returns status, profiles, messages and data guard', () async {
      final response = await get('/api/v1/dashboard');
      expect(response.statusCode, HttpStatus.ok);
      final body = jsonDecode(await response.transform(utf8.decoder).join()) as Map;

      final status = body['status'] as Map;
      expect(status['gateway'], 'running');
      expect((status['device'] as Map)['batteryPercent'], 96);
      expect(status['proxy'], isA<Map>());
      expect(status['dataGuard'], isA<Map>());
      expect((status['dataGuard'] as Map)['enabled'], isTrue);

      final profiles = (body['profiles'] as List).cast<Map>();
      expect(profiles.length, 2);
      expect(profiles.first.containsKey('iccid'), isFalse);
      expect(profiles.first['id'], startsWith('pid_'));
      expect(profiles.first['iccidPrefix'], '890100');
      expect(profiles.first['iccidSuffix'], '0001');

      final messages = (body['messages'] as List).cast<Map>();
      expect(messages.length, 2);
      expect(messages.first['otp'], '194820');

      final guard = body['dataGuard'] as Map;
      expect((guard['capabilities'] as Map)['canEnforce'], isFalse);
      expect(guard['subscriptions'], isA<List>());
      expect(body['readers'], isA<List>());
      expect((body['readers'] as List), isNotEmpty);
      expect(body['keepAliveRules'], isA<List>());

      // Web Console posts 1-based slot index ("2") to /api/v1/delete/request.
      final delReq = await post(
        '/api/v1/delete/request',
        payload: {'profile': '2'},
      );
      expect(delReq.status, HttpStatus.ok);
      expect((delReq.body! as Map)['target'], 'Saily US (+1 805)');
      expect((delReq.body! as Map)['token'], isNotEmpty);
    });

    test('delete confirm rejects mismatched target profile and deletes only on match', () async {
      final delReq = await post(
        '/api/v1/delete/request',
        payload: {'profile': '8901000000000000002'},
      );
      expect(delReq.status, HttpStatus.ok);
      final deleteToken = (delReq.body! as Map)['token'] as String;
      expect(deleteToken, isNotEmpty);

      // Confirming with a mismatched profile selector must be rejected without
      // deleting the originally requested profile.
      final mismatchConfirm = await post(
        '/api/v1/delete/confirm',
        payload: {'token': deleteToken, 'profile': '8901000000000000001'},
      );
      expect(mismatchConfirm.status, HttpStatus.conflict);
      expect(
        (mismatchConfirm.body! as Map)['error'],
        'delete_target_mismatch',
      );
      expect(profiles.deletedIccids, isEmpty);

      // Confirming with the bound profile succeeds and deletes that profile.
      final matchedConfirm = await post(
        '/api/v1/delete/confirm',
        payload: {'token': deleteToken, 'profile': '8901000000000000002'},
      );
      expect(matchedConfirm.status, HttpStatus.ok);
      expect((matchedConfirm.body! as Map).containsKey('iccid'), isFalse);
      expect((matchedConfirm.body! as Map)['profileId'], startsWith('pid_'));
      expect(profiles.deletedIccids, ['8901000000000000002']);
    });

    test('proxy test rejects non-loopback SSRF URLs and never leaks saved secret to another port', () async {
      await AppSettings().setProxyControllerUrl('http://127.0.0.1:9090');
      await AppSettings().setProxySecret('super_secret_clash_token');

      final ssrfAttempt = await post(
        '/api/v1/proxy/test',
        payload: {'controllerUrl': 'http://198.51.100.10:9090'},
      );
      expect(ssrfAttempt.status, HttpStatus.conflict);
      expect((ssrfAttempt.body! as Map)['error'], 'invalid_controller_url');

      final configAttempt = await post(
        '/api/v1/proxy/config',
        payload: {'controllerUrl': 'https://evil.example.com:9090'},
      );
      expect(configAttempt.status, HttpStatus.conflict);
      expect((configAttempt.body! as Map)['error'], 'invalid_controller_url');

      String? capturedAuthHeader;
      final probeServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => probeServer.close(force: true));
      probeServer.listen((HttpRequest req) async {
        capturedAuthHeader = req.headers.value(HttpHeaders.authorizationHeader);
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'version': 'mihomo-test', 'proxies': <String, Object?>{}}));
        await req.response.close();
      });

      final differentLoopbackPort = await post(
        '/api/v1/proxy/test',
        payload: {'controllerUrl': 'http://127.0.0.1:${probeServer.port}'},
      );
      expect(differentLoopbackPort.status, HttpStatus.ok);
      expect(capturedAuthHeader, isNull);
    });

    test('sms history endpoint honours the limit and keeps otp', () async {
      final response = await get('/api/v1/sms/history?limit=1');
      expect(response.statusCode, HttpStatus.ok);
      final body = jsonDecode(await response.transform(utf8.decoder).join()) as Map;
      final messages = (body['messages'] as List).cast<Map>();
      expect(messages.length, 1);
      expect(messages.single['otp'], '194820');
      expect(messages.single['delivered'], isTrue);
    });

    test('data guard config toggles are persisted and echoed', () async {
      final result = await post(
        '/api/v1/dataguard',
        payload: {'enabled': false, 'restoreOnRevert': false},
      );
      expect(result.status, HttpStatus.ok);
      final body = result.body! as Map;
      expect(body['enabled'], isFalse);
      expect(body['restoreOnRevert'], isFalse);

      final status = (jsonDecode(
        await (await get('/api/v1/status')).transform(utf8.decoder).join(),
      ) as Map)['dataGuard'] as Map;
      expect(status['enabled'], isFalse);
      expect(status['restoreOnRevert'], isFalse);
    });

    test('data guard apply reports a missing subscription instead of faking success', () async {
      final result = await post('/api/v1/dataguard/apply');
      expect(result.status, HttpStatus.conflict);
      expect((result.body! as Map)['error'], 'subscription_not_found');
    });

    Future<({int status, Object? body})> delete(String path) async {
      final request = await client.deleteUrl(
        Uri.parse('http://127.0.0.1:${RemoteGatewayService.port}$path'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      final response = await request.close();
      final text = await response.transform(utf8.decoder).join();
      return (
        status: response.statusCode,
        body: text.isEmpty ? null : jsonDecode(text),
      );
    }

    void answerMockLocation(Map<String, Object?> Function() status) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('ee.nekoko.mock_location'),
        (call) async => switch (call.method) {
          'getStatus' => status(),
          'startMockLocation' || 'stopMockLocation' => true,
          _ => null,
        },
      );
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('ee.nekoko.mock_location'),
          null,
        );
      });
    }

    Map<String, Object?> idleLocation() => <String, Object?>{
          'isMocking': false,
          'mode': 'system',
          'latitude': 0.0,
          'longitude': 0.0,
          'accuracy': 0.0,
          'isMockApp': true,
          'isShizukuAvailable': false,
          'providers': <String>[],
        };

    test('location endpoint reports the injection state', () async {
      answerMockLocation(idleLocation);
      final response = await get('/api/v1/location');
      expect(response.statusCode, HttpStatus.ok);
      final body = jsonDecode(await response.transform(utf8.decoder).join()) as Map;
      expect(body['injecting'], isFalse);
      expect(body['mode'], 'system');
      expect(body['isMockApp'], isTrue);
      expect(body['providers'], isEmpty);
    });

    test('location injection requires coordinates', () async {
      final result = await post('/api/v1/location', payload: {'label': '某地'});
      expect(result.status, HttpStatus.conflict);
      expect((result.body! as Map)['error'], 'coordinates_required');
    });

    test('location injection rejects an out-of-range latitude', () async {
      final result = await post(
        '/api/v1/location',
        payload: {'latitude': 91, 'longitude': 0},
      );
      expect(result.status, HttpStatus.conflict);
      expect((result.body! as Map)['error'], 'latitude_out_of_range');
    });

    test('location injection reports the native refusal instead of success',
        () async {
      // No mock app permission: the plugin registers no test provider and
      // answers false, which must surface as a failure, not a 200.
      answerMockLocation(idleLocation);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('ee.nekoko.mock_location'),
        (call) async => switch (call.method) {
          'getStatus' => idleLocation(),
          'startMockLocation' => false,
          _ => null,
        },
      );
      final result = await post(
        '/api/v1/location',
        payload: {'latitude': 22.3193, 'longitude': 114.1694},
      );
      expect(result.status, HttpStatus.conflict);
      expect((result.body! as Map)['success'], isFalse);
      expect((result.body! as Map)['error'], 'injection_failed');
    });

    test('location injection succeeds and shows up in the dashboard status',
        () async {
      answerMockLocation(() => <String, Object?>{
            'isMocking': true,
            'mode': 'system',
            'latitude': 22.3193,
            'longitude': 114.1694,
            'accuracy': 3.0,
            'isMockApp': true,
            'isShizukuAvailable': false,
            'providers': <String>['gps', 'network'],
          });
      final result = await post(
        '/api/v1/location',
        payload: {
          'latitude': 22.3193,
          'longitude': 114.1694,
          'label': '香港尖沙咀',
        },
      );
      expect(result.status, HttpStatus.ok);
      final body = result.body! as Map;
      expect(body['success'], isTrue);
      expect(body['injecting'], isTrue);
      expect(body['label'], '香港尖沙咀');

      final dashboard = jsonDecode(
        await (await get('/api/v1/dashboard')).transform(utf8.decoder).join(),
      ) as Map;
      final location = (dashboard['status'] as Map)['location'] as Map;
      expect(location['injecting'], isTrue);
      expect(location['providers'], ['gps', 'network']);
    });

    test('deleting the location stops the injection', () async {
      answerMockLocation(idleLocation);
      final result = await delete('/api/v1/location');
      expect(result.status, HttpStatus.ok);
      expect((result.body! as Map)['success'], isTrue);
      expect((result.body! as Map)['injecting'], isFalse);
    });

    Map<String, Object?> textCommand(String name, [String argument = '']) {
      final text = argument.isEmpty ? '/$name' : '/$name $argument';
      return {
        'update_id': 900,
        'message': {
          'message_id': 900,
          'from': {'id': 10000001, 'is_bot': false},
          'chat': {'id': 10000001, 'type': 'private'},
          'text': text,
        },
      };
    }

    test('guard command reports state and the real enforcement capability', () async {
      final payload = await service.handleTelegramUpdateForTesting(
        textCommand('guard'),
        '10000001',
      );
      final text = '${payload!['text']}';
      expect(text, contains('流量卫士'));
      expect(text, contains('强制能力'));
      // The test host has no MODIFY_PHONE_STATE and no root, so the reply must
      // state that enforcement is unavailable rather than imply it worked.
      expect(text, contains('不可用'));
      final rows = (payload['reply_markup'] as Map)['inline_keyboard'] as List;
      expect(rows, isNotEmpty);
    });

    test('guard_toggle flips the persisted setting', () async {
      final before = AppSettings().dataGuardEnabled;
      await service.handleTelegramUpdateForTesting(
        textCommand('guard_toggle'),
        '10000001',
      );
      expect(AppSettings().dataGuardEnabled, isNot(before));
    });

    test('proxy command explains the controller state and where to configure it', () async {
      final payload = await service.handleTelegramUpdateForTesting(
        textCommand('proxy'),
        '10000001',
      );
      final text = '${payload!['text']}';
      expect(text, contains('代理联动'));
      expect(text, contains('控制器'));
      expect(text, contains('配置入口'));
      // No Clash controller runs in the test host: it must say disconnected.
      expect(text, contains('未连接'));
    });

    test('status summary names the virtual location state', () async {
      answerMockLocation(() => <String, Object?>{
            'isMocking': true,
            'mode': 'system',
            'latitude': 22.3193,
            'longitude': 114.1694,
            'accuracy': 3.0,
            'isMockApp': true,
            'isShizukuAvailable': false,
            'providers': <String>['gps'],
          });
      await post(
        '/api/v1/location',
        payload: {'latitude': 22.3193, 'longitude': 114.1694, 'label': '香港尖沙咀'},
      );

      final payload = await service.handleTelegramUpdateForTesting(
        textCommand('status'),
        '10000001',
      );
      final text = '${payload!['text']}';
      expect(text, contains('虚拟定位'));
      expect(text, contains('正在注入'));
      expect(text, contains('香港尖沙咀'));
      expect(text, contains('22.3193'));
    });

    test('tunnel command surfaces the Cloudflare channel with a masked id', () async {
      final payload = await service.handleTelegramUpdateForTesting(
        textCommand('tunnel'),
        '10000001',
      );
      final text = '${payload!['text']}';
      expect(text, contains('Cloudflare 加密隧道'));
      expect(text, contains('通道 ID'));
      expect(text, contains('加密存储'));
      expect(text, contains('配置位置'));
      // The full channel id must never be printed back to the chat.
      expect(text, isNot(contains('ch_7a4c947e0aa1')));
      expect(text, contains('ch_7a4…0aa1'));
    });

    test('telegram download failure reply never echoes raw activation code or secret tokens', () async {
      final payload = await service.handleTelegramUpdateForTesting(
        textCommand('download', 'LPA:1\$smdp.evil.example\$SECRET-MATCHING-ID-9988'),
        '10000001',
      );
      final text = '${payload!['text']}';
      expect(text, contains('下载失败：control_error'));
      expect(text, isNot(contains('SECRET-MATCHING-ID-9988')));
      expect(text, isNot(contains('LPA:1\$smdp.evil.example')));
      expect(text, isNot(contains('bot123456:ABCDEF_TOKEN')));
    });

    test('proxy endpoint redacts raw ICCID customRules keys and rejects invalid JSON field types with 409', () async {
      addTearDown(() => AppSettings().setProxyCustomRules(const {}));
      await AppSettings().setProxyCustomRules({
        '8901000000000000001': 'HK-Node-1',
        'US': 'US-Node-1',
      });

      final proxyRes = await get('/api/v1/proxy');
      expect(proxyRes.statusCode, HttpStatus.ok);
      final proxyBody =
          jsonDecode(await proxyRes.transform(utf8.decoder).join()) as Map;
      final rules = Map<String, Object?>.from(proxyBody['customRules'] as Map);
      expect(rules.containsKey('8901000000000000001'), isFalse);
      expect(rules['US'], 'US-Node-1');
      final opaqueKey = rules.keys.firstWhere((k) => k.startsWith('pid_'));
      expect(rules[opaqueKey], 'HK-Node-1');

      // Writing back using the opaque pid_<16hex> handle maps to the real ICCID.
      final saveOpaque = await post(
        '/api/v1/proxy/config',
        payload: {
          'customRules': {opaqueKey: 'HK-Node-2'},
        },
      );
      expect(saveOpaque.status, HttpStatus.ok);
      expect(AppSettings().proxyCustomRules['8901000000000000001'], 'HK-Node-2');

      // Non-string optional fields must return controlled 409 errors, not 500.
      final badSecret = await post(
        '/api/v1/proxy/config',
        payload: {'secret': 12345},
      );
      expect(badSecret.status, HttpStatus.conflict);
      expect((badSecret.body! as Map)['error'], 'invalid_secret');

      final badCc = await post(
        '/api/v1/download',
        payload: {
          'activationCode': 'LPA:1\$rsp.example.com\$CODE',
          'confirmationCode': 9999,
        },
      );
      expect(badCc.status, HttpStatus.conflict);
      expect((badCc.body! as Map)['error'], 'invalid_confirmation_code');

      // Unknown or stale pid_<16hex> keys must fail closed with 409 profile_not_found.
      final unknownOpaque = await post(
        '/api/v1/proxy/config',
        payload: {
          'customRules': {'pid_deadbeefcafebabe': 'JP-Node-1'},
        },
      );
      expect(unknownOpaque.status, HttpStatus.conflict);
      expect((unknownOpaque.body! as Map)['error'], 'profile_not_found');
      expect(
        AppSettings().proxyCustomRules.containsKey('pid_deadbeefcafebabe'),
        isFalse,
      );

      // BCD F-padded ICCIDs are also redacted to pid_* on GET and restored on POST.
      await AppSettings().setProxyCustomRules({
        '8985200000000000001F': 'SG-Node-1',
      });
      final bcdRes = await get('/api/v1/proxy');
      final bcdBody =
          jsonDecode(await bcdRes.transform(utf8.decoder).join()) as Map;
      final bcdRules = Map<String, Object?>.from(bcdBody['customRules'] as Map);
      expect(bcdRules.containsKey('8985200000000000001F'), isFalse);
      final bcdOpaque = bcdRules.keys.single;
      expect(bcdOpaque, startsWith('pid_'));
      final saveBcdOpaque = await post(
        '/api/v1/proxy/config',
        payload: {
          'customRules': {bcdOpaque: 'SG-Node-2'},
        },
      );
      expect(saveBcdOpaque.status, HttpStatus.ok);
      expect(
        AppSettings().proxyCustomRules['8985200000000000001F'],
        'SG-Node-2',
      );

      // Non-boolean string values on boolean endpoints must return 409 instead of silently coercing to false.
      await AppSettings().setDataGuardEnabled(true);
      final badGuardBool = await post(
        '/api/v1/dataguard',
        payload: {'enabled': 'true'},
      );
      expect(badGuardBool.status, HttpStatus.conflict);
      expect((badGuardBool.body! as Map)['error'], 'invalid_enabled');
      expect(AppSettings().dataGuardEnabled, isTrue);

      final badKeepAliveBool = await post(
        '/api/v1/keepalive',
        payload: {'profile': '8901000000000000001', 'runNow': 'false'},
      );
      expect(badKeepAliveBool.status, HttpStatus.conflict);
      expect((badKeepAliveBool.body! as Map)['error'], 'invalid_run_now');
    });

    test('error redaction masks BCD F-padded ICCIDs and 32-digit EIDs', () async {
      final res = await post(
        '/api/v1/download',
        payload: {
          'activationCode':
              'LPA:1\$smdp.evil.example\$SECRET-MATCHING-ID-BCD-EID',
        },
      );
      expect(res.status, HttpStatus.internalServerError);
      final detail = '${(res.body! as Map)['detail']}';
      expect(detail, isNot(contains('8985200000000000001F')));
      expect(detail, isNot(contains('89049032005008882600033148712345')));
      expect(detail, contains('89****001F'));
      expect(detail, contains('89****2345'));
    });

    test('cooldown retry button drops oversized callback_data exceeding 64 UTF-8 bytes', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(
        'remote_gateway.last_switch.v1',
        DateTime.now().millisecondsSinceEpoch,
      );
      // Long Chinese alias (> 20 CJK chars => > 60 UTF-8 bytes) would exceed Telegram's 64-byte limit.
      final longAlias = '非常长的中文运营商测试卡片名称用于触发冷却按钮超限校验';
      profiles.addExtraProfile(
        RemoteProfileEntry(
          iccid: '8901000000000000009',
          rawIccid: '8901000000000000009',
          alias: longAlias,
          enabled: false,
        ),
      );
      final payload = await service.handleTelegramUpdateForTesting(
        textCommand('use_temp', longAlias),
        '10000001',
      );
      expect(payload, isNotNull);
      final markup = payload!['reply_markup'] as Map?;
      final rows = (markup?['inline_keyboard'] as List?) ?? const [];
      expect(rows, isNotEmpty);
      final callbacks = <String>[];
      for (final row in rows.cast<List>()) {
        for (final btn in row.cast<Map>()) {
          final cb = '${btn['callback_data'] ?? ''}';
          callbacks.add(cb);
          expect(utf8.encode(cb).length, lessThanOrEqualTo(64));
        }
      }
      expect(callbacks, contains('cmd:list'));
    });

    test('resumeIfEnabled does not restart gateway when both gateway and sms relay are disabled', () async {
      final disabledService = RemoteGatewayService(
        smsRelay: _DisabledWithCredentialsRelay(),
        profiles: profiles,
        bindAddress: InternetAddress.loopbackIPv4,
      );
      await disabledService.resumeIfEnabled();
      expect(disabledService.isRunning, isFalse);
    });

    test('webhook configure restricts unauthenticated ADB bootstrap to initial loopback setup and rejects CRLF tokens', () async {
      Future<({int status, Object? body})> postWebhookConfig(
        Map<String, Object?> payload, {
        String? bearer,
        bool adbBootstrap = false,
        String? origin,
      }) async {
        final req = await client.postUrl(
          Uri.parse(
            'http://127.0.0.1:${RemoteGatewayService.port}/api/v1/webhook/configure',
          ),
        );
        req.headers.contentType = ContentType.json;
        if (bearer != null) {
          req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
        }
        if (adbBootstrap) {
          req.headers.set('X-Adb-Bootstrap', '1');
        }
        if (origin != null) {
          req.headers.set('Origin', origin);
        }
        req.write(jsonEncode(payload));
        final resp = await req.close();
        final text = await resp.transform(utf8.decoder).join();
        return (
          status: resp.statusCode,
          body: text.isEmpty ? null : jsonDecode(text),
        );
      }

      // 1. Unauthenticated bootstrap must NOT allow configuring an external exfiltration host.
      final extAttempt = await postWebhookConfig(
        {
          'endpoint': 'https://attacker.example/steal-sms',
          'token': 'attacker_bootstrap_token_123456',
          'enabled': true,
        },
        adbBootstrap: true,
      );
      expect(extAttempt.status, HttpStatus.unauthorized);
      expect(relay.savedWebhookEndpoint, isNull);

      // 2. Browser cross-origin requests with Origin header are blocked even on loopback.
      final csrfAttempt = await postWebhookConfig(
        {
          'endpoint': 'http://127.0.0.1:9787/webhook',
          'token': 'valid_loopback_token_123456',
          'enabled': true,
        },
        adbBootstrap: true,
        origin: 'https://evil.example',
      );
      expect(csrfAttempt.status, HttpStatus.unauthorized);

      // 3. CRLF / header-injection or weak short tokens fail closed with 409 invalid_token.
      final crlfAttempt = await postWebhookConfig(
        {
          'endpoint': 'http://127.0.0.1:9787/webhook',
          'token': 'valid_prefix_12345\r\nX-Injected: 1',
          'enabled': true,
        },
        bearer: _token,
      );
      expect(crlfAttempt.status, HttpStatus.conflict);
      expect((crlfAttempt.body! as Map)['error'], 'invalid_token');

      // 4. First-time loopback ADB bootstrap with a clean token succeeds.
      const hubToken = 'hub_bootstrap_token_1234567890';
      final firstBootstrap = await postWebhookConfig(
        {
          'endpoint': 'http://127.0.0.1:9787/webhook',
          'token': hubToken,
          'enabled': true,
        },
        adbBootstrap: true,
      );
      expect(firstBootstrap.status, HttpStatus.ok);
      expect(relay.savedWebhookToken, hubToken);

      // 5. Once paired, unauthenticated X-Adb-Bootstrap can no longer overwrite webhook config.
      final overwriteAttempt = await postWebhookConfig(
        {
          'endpoint': 'http://127.0.0.1:19999/hijack',
          'token': 'hijack_token_1234567890_evil',
          'enabled': true,
        },
        adbBootstrap: true,
      );
      expect(overwriteAttempt.status, HttpStatus.unauthorized);
      expect(relay.savedWebhookToken, hubToken);

      // 6. Authenticated hub re-configuration with Bearer hubToken still succeeds.
      final authedUpdate = await postWebhookConfig(
        {
          'endpoint': 'https://hub.example.com/webhook',
          'token': hubToken,
          'enabled': true,
        },
        bearer: hubToken,
      );
      expect(authedUpdate.status, HttpStatus.ok);
      expect(relay.savedWebhookEndpoint, 'https://hub.example.com/webhook');
    });

    test('ProxyLinkageService rejects query, fragment, and path-smuggling loopback URLs', () {
      expect(
        ProxyLinkageService.isLoopbackControllerUrl('http://127.0.0.1:9090'),
        isTrue,
      );
      expect(
        ProxyLinkageService.isLoopbackControllerUrl('http://[::1]:9090/'),
        isTrue,
      );
      for (final bad in const [
        'http://127.0.0.1:9090?evil=1#',
        'http://127.0.0.1:9090#fragment',
        'http://127.0.0.1:9090/subpath',
        'http://user@127.0.0.1:9090',
        'http://192.168.1.10:9090',
      ]) {
        expect(
          ProxyLinkageService.isLoopbackControllerUrl(bad),
          isFalse,
          reason: 'Expected controller URL to be rejected: $bad',
        );
      }
    });
  });
}

class _Profiles implements RemoteProfileControl {
  final List<RemoteProfileEntry> _entries = [
    const RemoteProfileEntry(
      iccid: '8901000000000000001',
      rawIccid: '8901000000000000001',
      alias: 'ClubSim HK (+852)',
      enabled: true,
    ),
    const RemoteProfileEntry(
      iccid: '8901000000000000002',
      rawIccid: '8901000000000000002',
      alias: 'Saily US (+1 805)',
      enabled: false,
    ),
  ];

  void addExtraProfile(RemoteProfileEntry entry) {
    _entries.add(entry);
  }
  final StreamController<NetworkStatusUpdate> _networks =
      StreamController<NetworkStatusUpdate>.broadcast();

  @override
  String? get selectedReaderId => 'reader_0';

  @override
  int? get networkSlotIndex => 1;

  @override
  Stream<NetworkStatusUpdate> get networkUpdates => _networks.stream;

  @override
  Future<void> refreshNetworkStatus() async {}

  @override
  Future<List<RemoteProfileEntry>> listProfiles() async => _entries;

  @override
  Future<void> enableProfile(String iccid) async {
    profilesEnabled = iccid;
  }

  String? profilesEnabled;

  @override
  Future<String> downloadProfile(
    String activationCode, {
    String? confirmationCode,
    void Function(String message)? onStatus,
  }) async {
    if (activationCode.contains('SECRET-MATCHING-ID')) {
      throw Exception(
        'Failed for $activationCode via bot123456:ABCDEF_TOKEN '
        'iccid=8985200000000000001F eid=89049032005008882600033148712345',
      );
    }
    return '';
  }

  final List<String> deletedIccids = <String>[];

  @override
  Future<void> deleteProfile(String iccid) async {
    deletedIccids.add(iccid);
  }

  @override
  Future<void> purgeSwitchNotifications() async {}

  @override
  Future<void> renameProfile(String iccid, String nickname) async {}

  @override
  Future<RemoteCardResourceInfo> getCardResourceInfo() async =>
      const RemoteCardResourceInfo(eid: '89049032005008882600033148712345');

  @override
  Future<List<RemoteReaderEntry>> listReaders() async => const [
    RemoteReaderEntry(id: 'reader_0', name: 'SIM2', selected: true),
  ];

  @override
  Future<RemoteReaderEntry> selectReader(String selector) async =>
      const RemoteReaderEntry(id: 'reader_0', name: 'SIM2', selected: true);
  @override
  Future<bool> accelerateNetworkSearch() async => true;
  @override
  Future<VowifiStatus?> vowifiStatus() async => null;
  @override
  Future<VowifiStatus?> setVowifiEnabled(bool enabled) async => null;
  @override
  Future<VowifiStatus?> setVowifiMode(VowifiCallingMode mode) async => null;
  @override
  Future<VowifiStatus?> setVowifiRoamingEnabled(bool enabled) async => null;
  @override
  Future<bool> reloadVowifi() async => false;
}

class _Relay extends SmsRelayService {
  _Relay();

  String? savedWebhookEndpoint;
  String? savedWebhookToken;

  @override
  Future<void> saveConfiguration({
    required String mode,
    required String? endpoint,
    required String? telegramChatId,
    String? cfChannelId,
    required String token,
    required bool enabled,
  }) async {
    if (mode == SmsRelayMode.webhook) {
      savedWebhookEndpoint = endpoint;
      savedWebhookToken = token;
    }
  }

  @override
  Future<RemoteGatewayConfiguration> loadGatewayConfiguration() async {
    return RemoteGatewayConfiguration(
      enabled: true,
      apiToken: _token,
      telegramToken: null,
      telegramChatId: null,
      webhookEndpoint: savedWebhookEndpoint,
      webhookToken: savedWebhookToken,
      canScheduleExactAlarms: false,
    );
  }

  @override
  Future<void> startGateway() async {}

  @override
  Future<void> stopGateway() async {}

  @override
  Future<void> scheduleGatewayRevert(DateTime deadline) async {}

  @override
  Future<void> cancelGatewayRevert() async {}

  @override
  Future<DeviceHealthStatus> getDeviceHealth() async => const DeviceHealthStatus(
    batteryPercent: 96,
    charging: true,
    powerSource: 'AC',
    temperatureCelsius: 31.2,
    networkType: 'Wi-Fi',
  );

  @override
  Future<List<SmsHistoryEntry>> loadHistory() async => [
    SmsHistoryEntry(
      id: 'newest',
      sender: 'AuthBank',
      body: 'Your verification code is 194820.',
      otp: '194820',
      slotIndex: 1,
      carrierName: 'Elisa',
      receivedAtMillis: DateTime.now().millisecondsSinceEpoch,
      mode: SmsRelayMode.telegram,
      delivered: true,
      errorCode: null,
    ),
    SmsHistoryEntry(
      id: 'older',
      sender: 'ServiceAlert',
      body: 'No numeric code here.',
      otp: null,
      slotIndex: 1,
      carrierName: 'Elisa',
      receivedAtMillis: DateTime.now().millisecondsSinceEpoch - 60000,
      mode: SmsRelayMode.telegram,
      delivered: false,
      errorCode: 'network_error',
    ),
  ];

  @override
  Future<SmsRelayConfiguration> loadConfiguration() async =>
      const SmsRelayConfiguration(
        mode: SmsRelayMode.cfWorker,
        enabled: true,
        endpoint: 'https://nexus-relay.example.workers.dev',
        telegramChatId: null,
        cfChannelId: 'ch_7a4c947e0aa1',
        tokenConfigured: true,
        webhookTokenConfigured: false,
        telegramTokenConfigured: false,
        cfTokenConfigured: true,
        lastDeliveryAtMillis: null,
        lastDeliveryError: null,
      );

  @override
  Future<int> retryFailedHistory({String? id}) async => 1;
}

class _DisabledWithCredentialsRelay extends _Relay {
  _DisabledWithCredentialsRelay();

  @override
  Future<RemoteGatewayConfiguration> loadGatewayConfiguration() async {
    return const RemoteGatewayConfiguration(
      enabled: false,
      apiToken: _token,
      telegramToken: '123456:saved_but_disabled_token',
      telegramChatId: '10000001',
      webhookEndpoint: 'https://hub.example.com/hook',
      webhookToken: 'saved_webhook_token',
      canScheduleExactAlarms: false,
    );
  }

  @override
  Future<SmsRelayConfiguration> loadConfiguration() async =>
      const SmsRelayConfiguration(
        mode: SmsRelayMode.telegram,
        enabled: false,
        endpoint: null,
        telegramChatId: '10000001',
        cfChannelId: null,
        tokenConfigured: true,
        webhookTokenConfigured: true,
        telegramTokenConfigured: true,
        cfTokenConfigured: false,
        lastDeliveryAtMillis: null,
        lastDeliveryError: null,
      );
}
