import 'dart:async';

import 'package:sqflite/sqflite.dart';

import 'database_service.dart';

/// Keep-alive & financial ledger metadata attached to a SIM/eSIM ICCID.
class ProfileLedgerEntry {
  const ProfileLedgerEntry({
    required this.iccid,
    this.displayLabel,
    this.phoneNumber,
    this.secondaryPhoneNumber,
    this.balance,
    this.currency = 'GBP',
    this.cycleCost,
    this.cycleDays,
    this.lastKeepaliveMs,
    this.nextExpiryMs,
    this.keepaliveMethod,
    this.notes,
    required this.updatedAtMs,
  });

  final String iccid;
  final String? displayLabel;
  final String? phoneNumber;
  final String? secondaryPhoneNumber;
  final double? balance;
  final String currency;
  final double? cycleCost;
  final int? cycleDays;
  final int? lastKeepaliveMs;
  final int? nextExpiryMs;
  final String? keepaliveMethod;
  final String? notes;
  final int updatedAtMs;

  DateTime? get nextExpiry => nextExpiryMs == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(nextExpiryMs!);

  DateTime? get lastKeepalive => lastKeepaliveMs == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(lastKeepaliveMs!);

  int? daysUntilExpiry({DateTime? now}) {
    final expiry = nextExpiry;
    if (expiry == null) return null;
    final ref = now ?? DateTime.now();
    final refDate = DateTime(ref.year, ref.month, ref.day);
    final expDate = DateTime(expiry.year, expiry.month, expiry.day);
    return expDate.difference(refDate).inDays;
  }

  ProfileLedgerEntry copyWith({
    String? iccid,
    String? displayLabel,
    String? phoneNumber,
    String? secondaryPhoneNumber,
    double? balance,
    bool clearBalance = false,
    String? currency,
    double? cycleCost,
    bool clearCycleCost = false,
    int? cycleDays,
    bool clearCycleDays = false,
    int? lastKeepaliveMs,
    int? nextExpiryMs,
    bool clearNextExpiry = false,
    String? keepaliveMethod,
    String? notes,
    int? updatedAtMs,
  }) => ProfileLedgerEntry(
    iccid: iccid ?? this.iccid,
    displayLabel: displayLabel ?? this.displayLabel,
    phoneNumber: phoneNumber ?? this.phoneNumber,
    secondaryPhoneNumber: secondaryPhoneNumber ?? this.secondaryPhoneNumber,
    balance: clearBalance ? null : (balance ?? this.balance),
    currency: currency ?? this.currency,
    cycleCost: clearCycleCost ? null : (cycleCost ?? this.cycleCost),
    cycleDays: clearCycleDays ? null : (cycleDays ?? this.cycleDays),
    lastKeepaliveMs: lastKeepaliveMs ?? this.lastKeepaliveMs,
    nextExpiryMs: clearNextExpiry ? null : (nextExpiryMs ?? this.nextExpiryMs),
    keepaliveMethod: keepaliveMethod ?? this.keepaliveMethod,
    notes: notes ?? this.notes,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
  );

  Map<String, Object?> toRow() => {
    'iccid': iccid,
    'display_label': displayLabel,
    'phone_number': phoneNumber,
    'secondary_phone_number': secondaryPhoneNumber,
    'balance': balance,
    'currency': currency,
    'cycle_cost': cycleCost,
    'cycle_days': cycleDays,
    'last_keepalive_ms': lastKeepaliveMs,
    'next_expiry_ms': nextExpiryMs,
    'keepalive_method': keepaliveMethod,
    'notes': notes,
    'updated_at_ms': updatedAtMs,
  };

  factory ProfileLedgerEntry.fromRow(Map<String, Object?> row) =>
      ProfileLedgerEntry(
        iccid: (row['iccid'] as String?) ?? '',
        displayLabel: row['display_label'] as String?,
        phoneNumber: row['phone_number'] as String?,
        secondaryPhoneNumber: row['secondary_phone_number'] as String?,
        balance: (row['balance'] as num?)?.toDouble(),
        currency: (row['currency'] as String?) ?? 'GBP',
        cycleCost: (row['cycle_cost'] as num?)?.toDouble(),
        cycleDays: row['cycle_days'] as int?,
        lastKeepaliveMs: row['last_keepalive_ms'] as int?,
        nextExpiryMs: row['next_expiry_ms'] as int?,
        keepaliveMethod: row['keepalive_method'] as String?,
        notes: row['notes'] as String?,
        updatedAtMs: (row['updated_at_ms'] as int?) ?? 0,
      );
}

/// An external account/service bound to a specific SIM/eSIM ICCID or number.
class BoundServiceEntry {
  const BoundServiceEntry({
    this.id,
    required this.iccid,
    this.phoneNumber,
    required this.serviceName,
    this.accountHint,
    this.category = 'other',
    this.notes,
    required this.createdAtMs,
    required this.updatedAtMs,
  });

  final int? id;
  final String iccid;
  final String? phoneNumber;
  final String serviceName;
  final String? accountHint;
  final String category;
  final String? notes;
  final int createdAtMs;
  final int updatedAtMs;

  BoundServiceEntry copyWith({
    int? id,
    String? iccid,
    String? phoneNumber,
    String? serviceName,
    String? accountHint,
    String? category,
    String? notes,
    int? createdAtMs,
    int? updatedAtMs,
  }) => BoundServiceEntry(
    id: id ?? this.id,
    iccid: iccid ?? this.iccid,
    phoneNumber: phoneNumber ?? this.phoneNumber,
    serviceName: serviceName ?? this.serviceName,
    accountHint: accountHint ?? this.accountHint,
    category: category ?? this.category,
    notes: notes ?? this.notes,
    createdAtMs: createdAtMs ?? this.createdAtMs,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
  );

  Map<String, Object?> toRow() => {
    if (id != null) 'id': id,
    'iccid': iccid,
    'phone_number': phoneNumber,
    'service_name': serviceName,
    'account_hint': accountHint,
    'category': category,
    'notes': notes,
    'created_at_ms': createdAtMs,
    'updated_at_ms': updatedAtMs,
  };

  factory BoundServiceEntry.fromRow(Map<String, Object?> row) =>
      BoundServiceEntry(
        id: row['id'] as int?,
        iccid: (row['iccid'] as String?) ?? '',
        phoneNumber: row['phone_number'] as String?,
        serviceName: (row['service_name'] as String?) ?? '',
        accountHint: row['account_hint'] as String?,
        category: (row['category'] as String?) ?? 'other',
        notes: row['notes'] as String?,
        createdAtMs: (row['created_at_ms'] as int?) ?? 0,
        updatedAtMs: (row['updated_at_ms'] as int?) ?? 0,
      );
}

/// Audit log record whenever a bound service is migrated between SIM cards.
class BindingHistoryEntry {
  const BindingHistoryEntry({
    this.id,
    required this.boundServiceId,
    required this.serviceName,
    required this.fromIccid,
    required this.toIccid,
    this.note,
    required this.changedAtMs,
  });

  final int? id;
  final int boundServiceId;
  final String serviceName;
  final String fromIccid;
  final String toIccid;
  final String? note;
  final int changedAtMs;

  factory BindingHistoryEntry.fromRow(Map<String, Object?> row) =>
      BindingHistoryEntry(
        id: row['id'] as int?,
        boundServiceId: (row['bound_service_id'] as int?) ?? 0,
        serviceName: (row['service_name'] as String?) ?? '',
        fromIccid: (row['from_iccid'] as String?) ?? '',
        toIccid: (row['to_iccid'] as String?) ?? '',
        note: row['note'] as String?,
        changedAtMs: (row['changed_at_ms'] as int?) ?? 0,
      );
}

class LedgerSummary {
  const LedgerSummary({
    required this.totalCards,
    required this.expiredCount,
    required this.expiring7DaysCount,
    required this.expiring30DaysCount,
    required this.totalBindings,
    required this.balanceByCurrency,
    required this.estimatedMonthlyCostByCurrency,
  });

  final int totalCards;
  final int expiredCount;
  final int expiring7DaysCount;
  final int expiring30DaysCount;
  final int totalBindings;
  final Map<String, double> balanceByCurrency;
  final Map<String, double> estimatedMonthlyCostByCurrency;
}

/// Local SQLite service managing per-ICCID keep-alive schedules, balances,
/// and service-to-number bindings with migration history.
class CardLedgerService {
  static final CardLedgerService _instance = CardLedgerService._internal();
  factory CardLedgerService() => _instance;

  CardLedgerService._internal()
    : _openDatabase = (() => DatabaseService().database);

  CardLedgerService.withDatabase(Future<Database> Function() openDatabase)
    : _openDatabase = openDatabase;

  final Future<Database> Function() _openDatabase;
  Future<Database>? _ready;

  /// Normalizes an ICCID by stripping whitespace/hyphens and trailing 'F' pad.
  static String normalizeIccid(String iccid) =>
      iccid.replaceAll(RegExp(r'[\s-]'), '').toUpperCase();

  /// Computes the next keep-alive expiry date given [cycleDays].
  ///
  /// When [fromToday] is `false` and [currentExpiry] is set, the cycle is added
  /// to [currentExpiry] so renewing early never loses remaining days.
  static DateTime computeNextExpiry({
    DateTime? currentExpiry,
    required int cycleDays,
    required bool fromToday,
    DateTime? now,
  }) {
    final safeDays = cycleDays <= 0 ? 30 : cycleDays;
    final ref = now ?? DateTime.now();
    final today = DateTime(ref.year, ref.month, ref.day);
    final anchor = (!fromToday && currentExpiry != null)
        ? DateTime(currentExpiry.year, currentExpiry.month, currentExpiry.day)
        : today;
    return anchor.add(Duration(days: safeDays));
  }

  /// Summarizes asset balances, monthly keep-alive burn, and upcoming deadlines.
  static LedgerSummary summarize(
    List<ProfileLedgerEntry> ledgers,
    List<BoundServiceEntry> bindings, {
    DateTime? now,
  }) {
    var expired = 0;
    var exp7 = 0;
    var exp30 = 0;
    final balanceByCurrency = <String, double>{};
    final monthlyByCurrency = <String, double>{};

    for (final entry in ledgers) {
      final days = entry.daysUntilExpiry(now: now);
      if (days != null) {
        if (days < 0) {
          expired++;
        } else if (days <= 7) {
          exp7++;
        } else if (days <= 30) {
          exp30++;
        }
      }
      final cur = entry.currency.trim().isEmpty
          ? 'USD'
          : entry.currency.trim().toUpperCase();
      if (entry.balance != null) {
        balanceByCurrency[cur] = (balanceByCurrency[cur] ?? 0) + entry.balance!;
      }
      if (entry.cycleCost != null &&
          entry.cycleCost! > 0 &&
          entry.cycleDays != null &&
          entry.cycleDays! > 0) {
        final monthly = entry.cycleCost! * (30.0 / entry.cycleDays!);
        monthlyByCurrency[cur] = (monthlyByCurrency[cur] ?? 0) + monthly;
      }
    }

    return LedgerSummary(
      totalCards: ledgers.length,
      expiredCount: expired,
      expiring7DaysCount: exp7,
      expiring30DaysCount: exp30,
      totalBindings: bindings.length,
      balanceByCurrency: balanceByCurrency,
      estimatedMonthlyCostByCurrency: monthlyByCurrency,
    );
  }

  Future<Database> _db() async {
    try {
      return await (_ready ??= _initialize());
    } catch (_) {
      _ready = null;
      rethrow;
    }
  }

  Future<Database> _initialize() async {
    final db = await _openDatabase();
    await db.execute('''
      CREATE TABLE IF NOT EXISTS profile_ledger (
        iccid TEXT PRIMARY KEY,
        display_label TEXT,
        phone_number TEXT,
        secondary_phone_number TEXT,
        balance REAL,
        currency TEXT NOT NULL DEFAULT 'GBP',
        cycle_cost REAL,
        cycle_days INTEGER,
        last_keepalive_ms INTEGER,
        next_expiry_ms INTEGER,
        keepalive_method TEXT,
        notes TEXT,
        updated_at_ms INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS bound_services (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        iccid TEXT NOT NULL,
        phone_number TEXT,
        service_name TEXT NOT NULL,
        account_hint TEXT,
        category TEXT NOT NULL DEFAULT 'other',
        notes TEXT,
        created_at_ms INTEGER NOT NULL,
        updated_at_ms INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_bound_services_iccid
      ON bound_services(iccid)
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS binding_history (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        bound_service_id INTEGER NOT NULL,
        service_name TEXT NOT NULL,
        from_iccid TEXT NOT NULL,
        to_iccid TEXT NOT NULL,
        note TEXT,
        changed_at_ms INTEGER NOT NULL
      )
    ''');
    return db;
  }

  Future<List<ProfileLedgerEntry>> listLedgers() async {
    final db = await _db();
    final rows = await db.query(
      'profile_ledger',
      orderBy:
          'CASE WHEN next_expiry_ms IS NULL THEN 1 ELSE 0 END, '
          'next_expiry_ms ASC, updated_at_ms DESC',
    );
    return rows.map(ProfileLedgerEntry.fromRow).toList();
  }

  Future<ProfileLedgerEntry?> getLedger(String iccid) async {
    final norm = normalizeIccid(iccid);
    if (norm.isEmpty) return null;
    final db = await _db();
    final rows = await db.query(
      'profile_ledger',
      where: 'iccid = ?',
      whereArgs: [norm],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return ProfileLedgerEntry.fromRow(rows.first);
  }

  Future<void> upsertLedger(ProfileLedgerEntry entry) async {
    final norm = normalizeIccid(entry.iccid);
    if (norm.isEmpty) throw ArgumentError('ICCID cannot be empty');
    final db = await _db();
    final normalized = entry.copyWith(
      iccid: norm,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    await db.insert(
      'profile_ledger',
      normalized.toRow(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteLedger(String iccid) async {
    final norm = normalizeIccid(iccid);
    final db = await _db();
    await db.delete('profile_ledger', where: 'iccid = ?', whereArgs: [norm]);
  }

  /// Marks a keep-alive action completed for [iccid], advancing `next_expiry_ms`
  /// and optionally deducting [deductedCost] from `balance`.
  Future<ProfileLedgerEntry?> markKeepAliveDone(
    String iccid, {
    required bool fromToday,
    double? deductedCost,
    DateTime? now,
  }) async {
    final existing = await getLedger(iccid);
    if (existing == null) return null;
    final ref = now ?? DateTime.now();
    final cycleDays = existing.cycleDays ?? 180;
    final nextDate = computeNextExpiry(
      currentExpiry: existing.nextExpiry,
      cycleDays: cycleDays,
      fromToday: fromToday,
      now: ref,
    );
    double? updatedBalance = existing.balance;
    if (deductedCost != null && deductedCost > 0 && updatedBalance != null) {
      updatedBalance = (updatedBalance - deductedCost).clamp(
        0.0,
        double.infinity,
      );
    }
    final updated = existing.copyWith(
      lastKeepaliveMs: ref.millisecondsSinceEpoch,
      nextExpiryMs: nextDate.millisecondsSinceEpoch,
      balance: updatedBalance,
      updatedAtMs: ref.millisecondsSinceEpoch,
    );
    await upsertLedger(updated);
    return updated;
  }

  Future<List<BoundServiceEntry>> listAllBindings() async {
    final db = await _db();
    final rows = await db.query(
      'bound_services',
      orderBy: 'service_name COLLATE NOCASE ASC, updated_at_ms DESC',
    );
    return rows.map(BoundServiceEntry.fromRow).toList();
  }

  Future<List<BoundServiceEntry>> listBindingsForIccid(String iccid) async {
    final norm = normalizeIccid(iccid);
    if (norm.isEmpty) return const [];
    final strippedF = norm.endsWith('F')
        ? norm.substring(0, norm.length - 1)
        : norm;
    final db = await _db();
    final rows = await db.query(
      'bound_services',
      where: 'iccid = ? OR iccid = ? OR iccid = ?',
      whereArgs: [norm, strippedF, '${strippedF}F'],
      orderBy: 'service_name COLLATE NOCASE ASC',
    );
    return rows.map(BoundServiceEntry.fromRow).toList();
  }

  Future<BoundServiceEntry> addBinding(BoundServiceEntry entry) async {
    final norm = normalizeIccid(entry.iccid);
    final db = await _db();
    final row = entry.copyWith(iccid: norm).toRow()..remove('id');
    final id = await db.insert('bound_services', row);
    return entry.copyWith(id: id, iccid: norm);
  }

  Future<void> updateBinding(BoundServiceEntry entry) async {
    if (entry.id == null) {
      throw ArgumentError('Cannot update BoundServiceEntry without id');
    }
    final db = await _db();
    final now = DateTime.now().millisecondsSinceEpoch;
    final row = entry
        .copyWith(iccid: normalizeIccid(entry.iccid), updatedAtMs: now)
        .toRow()
      ..remove('id');
    await db.update(
      'bound_services',
      row,
      where: 'id = ?',
      whereArgs: [entry.id],
    );
  }

  Future<void> deleteBinding(int id) async {
    final db = await _db();
    await db.delete('bound_services', where: 'id = ?', whereArgs: [id]);
  }

  /// Migrates a bound service to a new ICCID/phone and appends an audit entry.
  Future<void> migrateBinding({
    required int bindingId,
    required String toIccid,
    String? toPhoneNumber,
    String? note,
  }) async {
    final targetIccid = normalizeIccid(toIccid);
    if (targetIccid.isEmpty) throw ArgumentError('Target ICCID cannot be empty');
    final db = await _db();
    final now = DateTime.now().millisecondsSinceEpoch;

    await db.transaction((tx) async {
      final rows = await tx.query(
        'bound_services',
        where: 'id = ?',
        whereArgs: [bindingId],
        limit: 1,
      );
      if (rows.isEmpty) return;
      final current = BoundServiceEntry.fromRow(rows.first);
      await tx.update(
        'bound_services',
        {
          'iccid': targetIccid,
          'phone_number': ?toPhoneNumber,
          'updated_at_ms': now,
        },
        where: 'id = ?',
        whereArgs: [bindingId],
      );
      await tx.insert('binding_history', {
        'bound_service_id': bindingId,
        'service_name': current.serviceName,
        'from_iccid': current.iccid,
        'to_iccid': targetIccid,
        'note': note,
        'changed_at_ms': now,
      });
    });
  }

  Future<List<BindingHistoryEntry>> listBindingHistory({int limit = 50}) async {
    final db = await _db();
    final rows = await db.query(
      'binding_history',
      orderBy: 'changed_at_ms DESC',
      limit: limit,
    );
    return rows.map(BindingHistoryEntry.fromRow).toList();
  }
}
