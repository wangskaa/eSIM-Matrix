import 'package:nlpa2/services/card_vault_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
  });

  group('LpaClipboardParser', () {
    test('parses clean GSMA LPA code with optional OID and CC flag', () {
      final parsed = LpaClipboardParser.parse(
        'LPA:1\$rsp.truphone.com\$MATCH-12345\$1.2.3.4\$1',
      );
      expect(parsed, isNotNull);
      expect(parsed!.smdpAddress, 'rsp.truphone.com');
      expect(parsed.matchingId, 'MATCH-12345');
      expect(parsed.smdpOid, '1.2.3.4');
      expect(parsed.confirmationCodeRequired, isTrue);
      expect(
        parsed.canonical,
        'LPA:1\$rsp.truphone.com\$MATCH-12345\$1.2.3.4\$1',
      );
    });

    test('extracts multiple LPA codes from noisy order email text', () {
      const email = '''
        Hi there, your UK eSIMs are ready:
        Card 1: lpa:1\$consumer.e-sim.global\$UK-VOXI-001.
        Card 2: (LPA:1\$smdp.io\$HK-3HK-002), please activate within 90 days!
        Duplicate: LPA:1\$smdp.io\$HK-3HK-002
      ''';
      final all = LpaClipboardParser.parseAll(email);
      expect(all, hasLength(2));
      expect(all[0].smdpAddress, 'consumer.e-sim.global');
      expect(all[0].matchingId, 'UK-VOXI-001');
      expect(all[1].smdpAddress, 'smdp.io');
      expect(all[1].matchingId, 'HK-3HK-002');
    });

    test('parses labeled SM-DP+ and Activation Code fallback lines', () {
      const snippet = '''
        SM-DP+ Address: prod.smdp-plus.rsp.goog
        Activation Code: 8F9A-7721-ABCD
        Confirmation Code: 9876
      ''';
      final parsed = LpaClipboardParser.parse(snippet);
      expect(parsed, isNotNull);
      expect(parsed!.smdpAddress, 'prod.smdp-plus.rsp.goog');
      expect(parsed.matchingId, '8F9A-7721-ABCD');
      expect(parsed.confirmationCodeRequired, isTrue);
      expect(parsed.confirmationCodeHint, '9876');
    });

    test('rejects invalid SM-DP+ hostnames and empty strings', () {
      expect(LpaClipboardParser.parse(''), isNull);
      expect(LpaClipboardParser.parse('LPA:1\$not_a_host\$ABC'), isNull);
      expect(LpaClipboardParser.parse('random text without code'), isNull);
    });
  });

  group('CardVaultService SQLite persistence', () {
    late Database db;
    late CardVaultService vault;

    setUp(() async {
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      vault = CardVaultService.withDatabase(() async => db);
    });

    tearDown(() async {
      await db.close();
    });

    test('supports CRUD, dedup lookup, and status transitions', () async {
      final now = DateTime(2026, 12, 22).millisecondsSinceEpoch;
      final added = await vault.addEntry(
        DormantEsimEntry(
          nickname: 'UK VOXI Spare',
          lpaCode: 'LPA:1\$rsp.vodafone.co.uk\$VOXI-001',
          smdpAddress: 'rsp.vodafone.co.uk',
          matchingId: 'VOXI-001',
          carrierName: 'Vodafone UK',
          countryCode: 'UK',
          purchasePrice: 10.0,
          currency: 'GBP',
          activateByMs: DateTime(2027, 3, 22).millisecondsSinceEpoch,
          predictedSizeBytes: 52000,
          createdAtMs: now,
          updatedAtMs: now,
        ),
      );
      expect(added.id, isNotNull);

      final found = await vault.findByLpa('LPA:1\$rsp.vodafone.co.uk\$VOXI-001');
      expect(found, isNotNull);
      expect(found!.nickname, 'UK VOXI Spare');

      await vault.markInstalled(added.id!, iccid: '8944150000000000001');
      final installed = await vault.listEntries(
        status: DormantEsimEntry.statusInstalled,
      );
      expect(installed, hasLength(1));
      expect(installed.first.installedIccid, '8944150000000000001');

      await vault.markDormant(added.id!);
      final dormant = await vault.listEntries(
        status: DormantEsimEntry.statusDormant,
      );
      expect(dormant, hasLength(1));
      expect(dormant.first.installedIccid, isNull);

      await vault.deleteEntry(added.id!);
      expect(await vault.listEntries(), isEmpty);
    });
  });
}
