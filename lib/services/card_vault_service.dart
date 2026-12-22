import 'dart:async';

import 'package:sqflite/sqflite.dart';

import 'database_service.dart';

/// Structured representation of a GSMA SGP.22 LPA activation code.
class ParsedLpaCode {
  const ParsedLpaCode({
    required this.raw,
    required this.canonical,
    required this.smdpAddress,
    required this.matchingId,
    this.smdpOid,
    this.confirmationCodeRequired = false,
    this.confirmationCodeHint,
  });

  final String raw;
  final String canonical;
  final String smdpAddress;
  final String matchingId;
  final String? smdpOid;
  final bool confirmationCodeRequired;
  final String? confirmationCodeHint;
}

/// Pure parser for extracting GSMA `LPA:1$...` activation codes from clean
/// strings or noisy clipboard/email/order snippets.
class LpaClipboardParser {
  static final RegExp _lpaPattern = RegExp(
    r'LPA:1\$[^\s<>"{}|\\^`]+',
    caseSensitive: false,
  );
  static final RegExp _hostnamePattern = RegExp(
    r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+$',
  );
  static final RegExp _smdpLinePattern = RegExp(
    r'(?:SM-?DP\+?(?:\s*Address|\s*Server|\s*Host)?|RSP(?:\s*Server)?)\s*[:：=]\s*([a-zA-Z0-9._-]+)',
    caseSensitive: false,
  );
  static final RegExp _matchingIdLinePattern = RegExp(
    r'(?:Matching\s*ID|Activation\s*Code|激活码|匹配码)\s*[:：=]\s*([^\s,;]+)',
    caseSensitive: false,
  );
  static final RegExp _ccLinePattern = RegExp(
    r'(?:Confirmation\s*Code|确认码)\s*[:：=]\s*([^\s,;]+)',
    caseSensitive: false,
  );

  static bool isValidHostname(String host) =>
      _hostnamePattern.hasMatch(host.trim());

  /// Parses the first valid LPA activation code from [input].
  static ParsedLpaCode? parse(String input) {
    final all = parseAll(input);
    return all.isEmpty ? null : all.first;
  }

  /// Extracts all unique valid LPA activation codes from [input].
  static List<ParsedLpaCode> parseAll(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return const [];

    final seen = <String>{};
    final results = <ParsedLpaCode>[];

    for (final match in _lpaPattern.allMatches(trimmed)) {
      var candidate = match.group(0) ?? '';
      // Strip common trailing punctuation from emails / chat messages.
      candidate = candidate.replaceAll(RegExp(r'[.,;)\]]+$'), '');
      final parsed = _parseSingleLpa(candidate);
      if (parsed != null && seen.add(parsed.canonical)) {
        results.add(parsed);
      }
    }

    if (results.isNotEmpty) return results;

    // Fallback: parse labeled two-line email/order formats like:
    // SM-DP+ Address: rsp.example.com
    // Activation Code: ABC-12345
    final smdpMatch = _smdpLinePattern.firstMatch(trimmed);
    final midMatch = _matchingIdLinePattern.firstMatch(trimmed);
    if (smdpMatch != null) {
      final smdp = smdpMatch.group(1)!.trim();
      final mid = midMatch?.group(1)?.trim() ?? '';
      final cc = _ccLinePattern.firstMatch(trimmed)?.group(1)?.trim();
      if (isValidHostname(smdp) && mid.isNotEmpty) {
        final ccRequired = cc != null && cc.isNotEmpty;
        final canonical = ccRequired
            ? 'LPA:1\$$smdp\$$mid\$\$1'
            : 'LPA:1\$$smdp\$$mid';
        return [
          ParsedLpaCode(
            raw: trimmed,
            canonical: canonical,
            smdpAddress: smdp,
            matchingId: mid,
            confirmationCodeRequired: ccRequired,
            confirmationCodeHint: ccRequired && cc != '1' ? cc : null,
          ),
        ];
      }
    }

    return const [];
  }

  static ParsedLpaCode? _parseSingleLpa(String raw) {
    final parts = raw.split('\$');
    if (parts.length < 2) return null;
    if (parts[0].toUpperCase() != 'LPA:1') return null;

    final smdp = parts[1].trim();
    if (smdp.isEmpty || !isValidHostname(smdp)) return null;

    final matchingId = parts.length > 2 ? parts[2].trim() : '';
    final smdpOid =
        parts.length > 3 && parts[3].trim().isNotEmpty ? parts[3].trim() : null;
    final rawCc =
        parts.length > 4 && parts[4].trim().isNotEmpty ? parts[4].trim() : null;
    final ccRequired = rawCc == '1' || (rawCc != null && rawCc != '0');

    final buffer = StringBuffer('LPA:1\$$smdp\$$matchingId');
    if (smdpOid != null || rawCc != null) {
      buffer.write('\$${smdpOid ?? ''}');
    }
    if (rawCc != null) {
      buffer.write('\$$rawCc');
    }

    return ParsedLpaCode(
      raw: raw,
      canonical: buffer.toString(),
      smdpAddress: smdp,
      matchingId: matchingId,
      smdpOid: smdpOid,
      confirmationCodeRequired: ccRequired,
      confirmationCodeHint: rawCc != null && rawCc != '1' && rawCc != '0'
          ? rawCc
          : null,
    );
  }
}

/// A dormant (not-yet-installed) or archived eSIM activation code in the vault.
class DormantEsimEntry {
  const DormantEsimEntry({
    this.id,
    required this.nickname,
    required this.lpaCode,
    required this.smdpAddress,
    required this.matchingId,
    this.smdpOid,
    this.confirmationCode,
    this.carrierName,
    this.countryCode,
    this.sourceNote,
    this.purchasePrice,
    this.currency = 'USD',
    this.activateByMs,
    this.predictedSizeBytes,
    this.status = statusDormant,
    this.installedIccid,
    this.installedAtMs,
    this.notes,
    required this.createdAtMs,
    required this.updatedAtMs,
  });

  static const String statusDormant = 'dormant';
  static const String statusInstalled = 'installed';
  static const String statusExpired = 'expired';

  final int? id;
  final String nickname;
  final String lpaCode;
  final String smdpAddress;
  final String matchingId;
  final String? smdpOid;
  final String? confirmationCode;
  final String? carrierName;
  final String? countryCode;
  final String? sourceNote;
  final double? purchasePrice;
  final String currency;
  final int? activateByMs;
  final int? predictedSizeBytes;
  final String status;
  final String? installedIccid;
  final int? installedAtMs;
  final String? notes;
  final int createdAtMs;
  final int updatedAtMs;

  bool get isDormant => status == statusDormant;
  bool get isInstalled => status == statusInstalled;

  DateTime? get activateBy => activateByMs == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(activateByMs!);

  int? daysUntilDeadline({DateTime? now}) {
    final deadline = activateBy;
    if (deadline == null) return null;
    final ref = now ?? DateTime.now();
    final refDate = DateTime(ref.year, ref.month, ref.day);
    final deadDate = DateTime(deadline.year, deadline.month, deadline.day);
    return deadDate.difference(refDate).inDays;
  }

  DormantEsimEntry copyWith({
    int? id,
    String? nickname,
    String? lpaCode,
    String? smdpAddress,
    String? matchingId,
    String? smdpOid,
    String? confirmationCode,
    String? carrierName,
    String? countryCode,
    String? sourceNote,
    double? purchasePrice,
    bool clearPurchasePrice = false,
    String? currency,
    int? activateByMs,
    bool clearActivateBy = false,
    int? predictedSizeBytes,
    String? status,
    String? installedIccid,
    int? installedAtMs,
    String? notes,
    int? createdAtMs,
    int? updatedAtMs,
  }) => DormantEsimEntry(
    id: id ?? this.id,
    nickname: nickname ?? this.nickname,
    lpaCode: lpaCode ?? this.lpaCode,
    smdpAddress: smdpAddress ?? this.smdpAddress,
    matchingId: matchingId ?? this.matchingId,
    smdpOid: smdpOid ?? this.smdpOid,
    confirmationCode: confirmationCode ?? this.confirmationCode,
    carrierName: carrierName ?? this.carrierName,
    countryCode: countryCode ?? this.countryCode,
    sourceNote: sourceNote ?? this.sourceNote,
    purchasePrice: clearPurchasePrice
        ? null
        : (purchasePrice ?? this.purchasePrice),
    currency: currency ?? this.currency,
    activateByMs: clearActivateBy ? null : (activateByMs ?? this.activateByMs),
    predictedSizeBytes: predictedSizeBytes ?? this.predictedSizeBytes,
    status: status ?? this.status,
    installedIccid: installedIccid ?? this.installedIccid,
    installedAtMs: installedAtMs ?? this.installedAtMs,
    notes: notes ?? this.notes,
    createdAtMs: createdAtMs ?? this.createdAtMs,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
  );

  Map<String, Object?> toRow() => {
    if (id != null) 'id': id,
    'nickname': nickname,
    'lpa_code': lpaCode,
    'smdp_address': smdpAddress,
    'matching_id': matchingId,
    'smdp_oid': smdpOid,
    'confirmation_code': confirmationCode,
    'carrier_name': carrierName,
    'country_code': countryCode,
    'source_note': sourceNote,
    'purchase_price': purchasePrice,
    'currency': currency,
    'activate_by_ms': activateByMs,
    'predicted_size_bytes': predictedSizeBytes,
    'status': status,
    'installed_iccid': installedIccid,
    'installed_at_ms': installedAtMs,
    'notes': notes,
    'created_at_ms': createdAtMs,
    'updated_at_ms': updatedAtMs,
  };

  factory DormantEsimEntry.fromRow(Map<String, Object?> row) =>
      DormantEsimEntry(
        id: row['id'] as int?,
        nickname: (row['nickname'] as String?) ?? '',
        lpaCode: (row['lpa_code'] as String?) ?? '',
        smdpAddress: (row['smdp_address'] as String?) ?? '',
        matchingId: (row['matching_id'] as String?) ?? '',
        smdpOid: row['smdp_oid'] as String?,
        confirmationCode: row['confirmation_code'] as String?,
        carrierName: row['carrier_name'] as String?,
        countryCode: row['country_code'] as String?,
        sourceNote: row['source_note'] as String?,
        purchasePrice: (row['purchase_price'] as num?)?.toDouble(),
        currency: (row['currency'] as String?) ?? 'USD',
        activateByMs: row['activate_by_ms'] as int?,
        predictedSizeBytes: row['predicted_size_bytes'] as int?,
        status: (row['status'] as String?) ?? statusDormant,
        installedIccid: row['installed_iccid'] as String?,
        installedAtMs: row['installed_at_ms'] as int?,
        notes: row['notes'] as String?,
        createdAtMs: (row['created_at_ms'] as int?) ?? 0,
        updatedAtMs: (row['updated_at_ms'] as int?) ?? 0,
      );
}

/// Local SQLite storage for unactivated ("dormant") eSIM LPA codes.
class CardVaultService {
  static final CardVaultService _instance = CardVaultService._internal();
  factory CardVaultService() => _instance;

  CardVaultService._internal()
    : _openDatabase = (() => DatabaseService().database);

  CardVaultService.withDatabase(Future<Database> Function() openDatabase)
    : _openDatabase = openDatabase;

  final Future<Database> Function() _openDatabase;
  Future<Database>? _ready;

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
      CREATE TABLE IF NOT EXISTS dormant_esim_vault (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        nickname TEXT NOT NULL,
        lpa_code TEXT NOT NULL,
        smdp_address TEXT NOT NULL,
        matching_id TEXT NOT NULL,
        smdp_oid TEXT,
        confirmation_code TEXT,
        carrier_name TEXT,
        country_code TEXT,
        source_note TEXT,
        purchase_price REAL,
        currency TEXT NOT NULL DEFAULT 'USD',
        activate_by_ms INTEGER,
        predicted_size_bytes INTEGER,
        status TEXT NOT NULL DEFAULT 'dormant',
        installed_iccid TEXT,
        installed_at_ms INTEGER,
        notes TEXT,
        created_at_ms INTEGER NOT NULL,
        updated_at_ms INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_dormant_esim_status
      ON dormant_esim_vault(status, activate_by_ms)
    ''');
    return db;
  }

  Future<List<DormantEsimEntry>> listEntries({String? status}) async {
    final db = await _db();
    final rows = await db.query(
      'dormant_esim_vault',
      where: status == null ? null : 'status = ?',
      whereArgs: status == null ? null : [status],
      orderBy:
          'CASE WHEN status = \'dormant\' THEN 0 ELSE 1 END, '
          'CASE WHEN activate_by_ms IS NULL THEN 1 ELSE 0 END, '
          'activate_by_ms ASC, created_at_ms DESC',
    );
    return rows.map(DormantEsimEntry.fromRow).toList();
  }

  Future<DormantEsimEntry?> findByLpa(String lpaCode) async {
    final db = await _db();
    final rows = await db.query(
      'dormant_esim_vault',
      where: 'lpa_code = ?',
      whereArgs: [lpaCode.trim()],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return DormantEsimEntry.fromRow(rows.first);
  }

  Future<DormantEsimEntry> addEntry(DormantEsimEntry entry) async {
    final db = await _db();
    final row = entry.toRow()..remove('id');
    final id = await db.insert('dormant_esim_vault', row);
    return entry.copyWith(id: id);
  }

  Future<void> updateEntry(DormantEsimEntry entry) async {
    if (entry.id == null) {
      throw ArgumentError('Cannot update DormantEsimEntry without id');
    }
    final db = await _db();
    final now = DateTime.now().millisecondsSinceEpoch;
    final row = entry.copyWith(updatedAtMs: now).toRow()..remove('id');
    await db.update(
      'dormant_esim_vault',
      row,
      where: 'id = ?',
      whereArgs: [entry.id],
    );
  }

  Future<void> markInstalled(int id, {String? iccid}) async {
    final db = await _db();
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.update(
      'dormant_esim_vault',
      {
        'status': DormantEsimEntry.statusInstalled,
        'installed_iccid': iccid,
        'installed_at_ms': now,
        'updated_at_ms': now,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<void> markDormant(int id) async {
    final db = await _db();
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.update(
      'dormant_esim_vault',
      {
        'status': DormantEsimEntry.statusDormant,
        'installed_iccid': null,
        'installed_at_ms': null,
        'updated_at_ms': now,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<void> deleteEntry(int id) async {
    final db = await _db();
    await db.delete('dormant_esim_vault', where: 'id = ?', whereArgs: [id]);
  }
}
