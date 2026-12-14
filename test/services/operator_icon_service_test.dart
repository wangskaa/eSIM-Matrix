import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nlpa2/services/database_service.dart';
import 'package:nlpa2/services/operator_icon_service.dart';
import 'package:sqflite/sqflite.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'concurrent operators resolving to the same imageUrl reuse one download and cache every key',
    () async {
      final db = _InMemoryIconDatabase();
      final requestStarted = Completer<void>();
      final downloadGate = Completer<http.Response>();
      var httpRequests = 0;
      const sharedUrl = 'https://operator-icons.pages.dev/icons/310/tmobile.png';
      final pngBytes = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4]);
      final expectedBase64 = base64Encode(pngBytes);

      final client = MockClient((request) {
        httpRequests++;
        expect(request.url.toString(), sharedUrl);
        if (!requestStarted.isCompleted) {
          requestStarted.complete();
        }
        return downloadGate.future;
      });
      addTearDown(client.close);

      final service = OperatorIconService.withDatabase(
        DatabaseService.withDatabase(db),
        httpClient: client,
        iconUrlResolver: ({
          required String mcc,
          required String mnc,
          String? gid1,
          String? gid2,
          String? profileName,
          String? serviceProviderName,
        }) async => sharedUrl,
      );

      await service.fetchMissingIcons([
        {'mcc': '310', 'mnc': '260'},
        {'mcc': '310', 'mnc': '240'},
        {'mcc': '310', 'mnc': '260', 'gid1': '1234', 'gid2': '56'},
      ]);

      // All three cache keys are awaiting the single in-flight HTTP request.
      await requestStarted.future;
      expect(httpRequests, 1);

      downloadGate.complete(http.Response.bytes(pngBytes, 200));
      await service.waitForPendingDownloads();

      expect(httpRequests, 1);
      expect(db.savedIcons, {
        '310-260--': expectedBase64,
        '310-240--': expectedBase64,
        '310-260-1234-56': expectedBase64,
      });
      expect(service.getIconFromMemory(mcc: '310', mnc: '260'), expectedBase64);
      expect(service.getIconFromMemory(mcc: '310', mnc: '240'), expectedBase64);
      expect(
        service.getIconFromMemory(
          mcc: '310',
          mnc: '260',
          gid1: '1234',
          gid2: '56',
        ),
        expectedBase64,
      );
      expect(
        service.getDecodedIconBytesFromMemory(mcc: '310', mnc: '240'),
        orderedEquals(pngBytes),
      );
      expect(
        service.getDecodedIconBytesFromMemory(
          mcc: '310',
          mnc: '260',
          gid1: '1234',
          gid2: '56',
        ),
        orderedEquals(pngBytes),
      );
    },
  );

  test(
    'subsequent cache key resolving to an already downloaded imageUrl reuses result without re-downloading',
    () async {
      final db = _InMemoryIconDatabase();
      var httpRequests = 0;
      const sharedUrl = 'https://operator-icons.pages.dev/icons/234/ee.png';
      final pngBytes = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 9, 8, 7]);
      final expectedBase64 = base64Encode(pngBytes);

      final client = MockClient((request) async {
        httpRequests++;
        return http.Response.bytes(pngBytes, 200);
      });
      addTearDown(client.close);

      final service = OperatorIconService.withDatabase(
        DatabaseService.withDatabase(db),
        httpClient: client,
        iconUrlResolver: ({
          required String mcc,
          required String mnc,
          String? gid1,
          String? gid2,
          String? profileName,
          String? serviceProviderName,
        }) async => sharedUrl,
      );

      await service.fetchMissingIcons([
        {'mcc': '234', 'mnc': '30'},
      ]);
      await service.waitForPendingDownloads();
      expect(httpRequests, 1);

      await service.fetchMissingIcons([
        {'mcc': '234', 'mnc': '33', 'gid1': 'AA'},
      ]);
      await service.waitForPendingDownloads();

      expect(httpRequests, 1);
      expect(db.savedIcons, {
        '234-30--': expectedBase64,
        '234-33-AA-': expectedBase64,
      });
      expect(
        service.getIconFromMemory(mcc: '234', mnc: '33', gid1: 'AA'),
        expectedBase64,
      );
    },
  );

  test(
    'failed shared download does not block a later retry for all cache keys',
    () async {
      final db = _InMemoryIconDatabase();
      var httpRequests = 0;
      const sharedUrl = 'https://operator-icons.pages.dev/icons/460/cmcc.png';
      final pngBytes = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 42]);
      final expectedBase64 = base64Encode(pngBytes);

      final client = MockClient((request) async {
        httpRequests++;
        if (httpRequests == 1) {
          return http.Response('temporary failure', 503);
        }
        return http.Response.bytes(pngBytes, 200);
      });
      addTearDown(client.close);

      final service = OperatorIconService.withDatabase(
        DatabaseService.withDatabase(db),
        httpClient: client,
        iconUrlResolver: ({
          required String mcc,
          required String mnc,
          String? gid1,
          String? gid2,
          String? profileName,
          String? serviceProviderName,
        }) async => sharedUrl,
      );

      final ops = [
        {'mcc': '460', 'mnc': '00'},
        {'mcc': '460', 'mnc': '02'},
      ];

      await service.fetchMissingIcons(ops);
      await service.waitForPendingDownloads();
      expect(httpRequests, 1);
      expect(db.savedIcons, isEmpty);

      await service.fetchMissingIcons(ops);
      await service.waitForPendingDownloads();
      expect(httpRequests, 2);
      expect(db.savedIcons, {
        '460-00--': expectedBase64,
        '460-02--': expectedBase64,
      });
    },
  );

  test(
    'database write failure on one key still caches in memory and saves sibling key',
    () async {
      final db = _InMemoryIconDatabase()..failKey = '505-01--';
      var httpRequests = 0;
      const sharedUrl = 'https://operator-icons.pages.dev/icons/505/telstra.png';
      final pngBytes = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 7, 7]);
      final expectedBase64 = base64Encode(pngBytes);

      final client = MockClient((request) async {
        httpRequests++;
        return http.Response.bytes(pngBytes, 200);
      });
      addTearDown(client.close);

      final service = OperatorIconService.withDatabase(
        DatabaseService.withDatabase(db),
        httpClient: client,
        iconUrlResolver: ({
          required String mcc,
          required String mnc,
          String? gid1,
          String? gid2,
          String? profileName,
          String? serviceProviderName,
        }) async => sharedUrl,
      );

      await service.fetchMissingIcons([
        {'mcc': '505', 'mnc': '01'},
        {'mcc': '505', 'mnc': '71'},
      ]);
      await service.waitForPendingDownloads();

      expect(httpRequests, 1);
      expect(db.savedIcons, {'505-71--': expectedBase64});
      expect(service.getIconFromMemory(mcc: '505', mnc: '01'), expectedBase64);
      expect(service.getIconFromMemory(mcc: '505', mnc: '71'), expectedBase64);
    },
  );

  test(
    'rejects non-HTTPS URLs, non-PNG responses, and oversized icon payloads',
    () async {
      final db = _InMemoryIconDatabase();
      var httpRequests = 0;

      final client = MockClient((request) async {
        httpRequests++;
        if (request.url.path.endsWith('/bad.png')) {
          return http.Response('<html>not a png</html>', 200);
        }
        return http.Response.bytes(
          Uint8List(OperatorIconService.maxIconBytes + 1)
            ..[0] = 0x89
            ..[1] = 0x50
            ..[2] = 0x4E
            ..[3] = 0x47,
          200,
        );
      });
      addTearDown(client.close);

      final service = OperatorIconService.withDatabase(
        DatabaseService.withDatabase(db),
        httpClient: client,
        iconUrlResolver: ({
          required String mcc,
          required String mnc,
          String? gid1,
          String? gid2,
          String? profileName,
          String? serviceProviderName,
        }) async {
          if (mnc == '01') return 'http://operator-icons.pages.dev/icons/1.png';
          if (mnc == '02') return 'https://operator-icons.pages.dev/icons/bad.png';
          return 'https://operator-icons.pages.dev/icons/huge.png';
        },
      );

      await service.fetchMissingIcons([
        {'mcc': '310', 'mnc': '01'},
        {'mcc': '310', 'mnc': '02'},
        {'mcc': '310', 'mnc': '03'},
      ]);
      await service.waitForPendingDownloads();

      // Only the 2 HTTPS URLs reach the network; neither invalid payload is saved.
      expect(httpRequests, 2);
      expect(db.savedIcons, isEmpty);
    },
  );

  test(
    'follows same-host HTTPS redirect and blocks cleartext downgrade, cross-host, or private-IP redirects',
    () async {
      final db = _InMemoryIconDatabase();
      final pngBytes = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 5, 6, 7]);
      final expectedBase64 = base64Encode(pngBytes);
      final seenUrls = <String>[];

      final client = MockClient((request) async {
        expect(request.followRedirects, isFalse);
        seenUrls.add(request.url.toString());
        switch (request.url.path) {
          case '/icons/redirect-ok.png':
            return http.Response(
              '',
              302,
              headers: {'location': '/icons/final-ok.png'},
            );
          case '/icons/final-ok.png':
            return http.Response.bytes(pngBytes, 200);
          case '/icons/redirect-http.png':
            return http.Response(
              '',
              302,
              headers: {
                'location': 'http://operator-icons.pages.dev/icons/cleartext.png',
              },
            );
          case '/icons/redirect-foreign.png':
            return http.Response(
              '',
              302,
              headers: {'location': 'https://evil.example/icons/hijack.png'},
            );
          default:
            fail('Unexpected request to ${request.url}');
        }
      });
      addTearDown(client.close);

      final service = OperatorIconService.withDatabase(
        DatabaseService.withDatabase(db),
        httpClient: client,
        iconUrlResolver: ({
          required String mcc,
          required String mnc,
          String? gid1,
          String? gid2,
          String? profileName,
          String? serviceProviderName,
        }) async => switch (mnc) {
          '10' => 'https://operator-icons.pages.dev/icons/redirect-ok.png',
          '11' => 'https://operator-icons.pages.dev/icons/redirect-http.png',
          '12' => 'https://operator-icons.pages.dev/icons/redirect-foreign.png',
          _ => 'https://127.0.0.1/icons/local.png',
        },
      );

      await service.fetchMissingIcons([
        {'mcc': '310', 'mnc': '10'},
        {'mcc': '310', 'mnc': '11'},
        {'mcc': '310', 'mnc': '12'},
        {'mcc': '310', 'mnc': '13'},
      ]);
      await service.waitForPendingDownloads();

      expect(db.savedIcons, {'310-10--': expectedBase64});
      expect(
        seenUrls,
        isNot(contains('http://operator-icons.pages.dev/icons/cleartext.png')),
      );
      expect(
        seenUrls,
        isNot(contains('https://evil.example/icons/hijack.png')),
      );
      expect(
        seenUrls,
        isNot(contains('https://127.0.0.1/icons/local.png')),
      );
    },
  );
}

class _InMemoryIconDatabase extends Fake implements Database {
  final Map<String, String> savedIcons = {};
  String? failKey;

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) async {
    if (table != 'operator_icons' || whereArgs == null) return [];
    if (whereArgs.length == 4) {
      final key =
          '${whereArgs[0]}-${whereArgs[1]}-${whereArgs[2]}-${whereArgs[3]}';
      final image = savedIcons[key];
      if (image != null) return [{'image': image}];
    }
    return [];
  }

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) async {
    if (table == 'operator_icons') {
      final key =
          '${values['mcc']}-${values['mnc']}-${values['gid1']}-${values['gid2']}';
      if (key == failKey) {
        throw StateError('simulated_db_error');
      }
      savedIcons[key] = values['image']! as String;
    }
    return 1;
  }
}
