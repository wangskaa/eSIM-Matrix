import 'package:nlpa2/services/card_ledger_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
  });

  group('CardLedgerService pure calculations', () {
    test('computeNextExpiry extends from today or preserves original expiry', () {
      final now = DateTime(2026, 12, 22);
      final currentExpiry = DateTime(2027, 1, 10);

      final fromToday = CardLedgerService.computeNextExpiry(
        currentExpiry: currentExpiry,
        cycleDays: 180,
        fromToday: true,
        now: now,
      );
      expect(fromToday, DateTime(2027, 6, 20));

      final fromExpiry = CardLedgerService.computeNextExpiry(
        currentExpiry: currentExpiry,
        cycleDays: 30,
        fromToday: false,
        now: now,
      );
      expect(fromExpiry, DateTime(2027, 2, 9));
    });

    test('summarize aggregates urgency counts, balances, and monthly cost', () {
      final now = DateTime(2026, 12, 22);
      final ledgers = [
        ProfileLedgerEntry(
          iccid: '8944150000000000001',
          balance: 10.0,
          currency: 'GBP',
          cycleCost: 0.30,
          cycleDays: 180,
          nextExpiryMs: DateTime(2026, 12, 20).millisecondsSinceEpoch, // expired
          updatedAtMs: now.millisecondsSinceEpoch,
        ),
        ProfileLedgerEntry(
          iccid: '8944200000000000002',
          balance: 5.0,
          currency: 'GBP',
          cycleCost: 3.0,
          cycleDays: 30,
          nextExpiryMs: DateTime(2026, 12, 27).millisecondsSinceEpoch, // <=7d
          updatedAtMs: now.millisecondsSinceEpoch,
        ),
        ProfileLedgerEntry(
          iccid: '8901260000000000003',
          balance: 12.0,
          currency: 'USD',
          cycleCost: 3.0,
          cycleDays: 30,
          nextExpiryMs: DateTime(2027, 1, 10).millisecondsSinceEpoch, // <=30d
          updatedAtMs: now.millisecondsSinceEpoch,
        ),
      ];
      final summary = CardLedgerService.summarize(ledgers, const [], now: now);
      expect(summary.totalCards, 3);
      expect(summary.expiredCount, 1);
      expect(summary.expiring7DaysCount, 1);
      expect(summary.expiring30DaysCount, 1);
      expect(summary.balanceByCurrency['GBP'], closeTo(15.0, 0.001));
      expect(summary.balanceByCurrency['USD'], closeTo(12.0, 0.001));
      expect(
        summary.estimatedMonthlyCostByCurrency['GBP'],
        closeTo(3.05, 0.001),
      );
      expect(
        summary.estimatedMonthlyCostByCurrency['USD'],
        closeTo(3.0, 0.001),
      );
    });
  });

  group('CardLedgerService SQLite persistence', () {
    late Database db;
    late CardLedgerService ledger;

    setUp(() async {
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      ledger = CardLedgerService.withDatabase(() async => db);
    });

    tearDown(() async {
      await db.close();
    });

    test('markKeepAliveDone updates expiry and deducts balance', () async {
      final now = DateTime(2026, 12, 22);
      await ledger.upsertLedger(
        ProfileLedgerEntry(
          iccid: '8944 1500 0000 0000 001',
          displayLabel: 'UK VOXI',
          phoneNumber: '+447700900123',
          balance: 10.0,
          currency: 'GBP',
          cycleCost: 0.50,
          cycleDays: 180,
          nextExpiryMs: DateTime(2026, 12, 25).millisecondsSinceEpoch,
          updatedAtMs: now.millisecondsSinceEpoch,
        ),
      );

      final updated = await ledger.markKeepAliveDone(
        '8944150000000000001',
        fromToday: true,
        deductedCost: 0.50,
        now: now,
      );
      expect(updated, isNotNull);
      expect(updated!.balance, closeTo(9.5, 0.001));
      expect(updated.nextExpiry, DateTime(2027, 6, 20));
    });

    test('service bindings support ICCID lookup (including F pad) and migration history', () async {
      final now = DateTime(2026, 12, 22).millisecondsSinceEpoch;
      final added = await ledger.addBinding(
        BoundServiceEntry(
          iccid: '8944150000000000001',
          phoneNumber: '+447700900123',
          serviceName: 'Telegram',
          accountHint: '@demo',
          category: 'social',
          createdAtMs: now,
          updatedAtMs: now,
        ),
      );

      // Should match even when profile ICCID has trailing 'F' padding.
      final foundWithF = await ledger.listBindingsForIccid(
        '8944150000000000001F',
      );
      expect(foundWithF, hasLength(1));
      expect(foundWithF.first.serviceName, 'Telegram');

      await ledger.migrateBinding(
        bindingId: added.id!,
        toIccid: '8944200000000000002',
        toPhoneNumber: '+447700900999',
        note: 'Moved before VOXI swap',
      );

      expect(await ledger.listBindingsForIccid('8944150000000000001'), isEmpty);
      final moved = await ledger.listBindingsForIccid('8944200000000000002');
      expect(moved, hasLength(1));
      expect(moved.first.phoneNumber, '+447700900999');

      final history = await ledger.listBindingHistory();
      expect(history, hasLength(1));
      expect(history.first.fromIccid, '8944150000000000001');
      expect(history.first.toIccid, '8944200000000000002');
      expect(history.first.note, 'Moved before VOXI swap');
    });
  });
}
