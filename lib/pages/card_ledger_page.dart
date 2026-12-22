import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../services/card_ledger_service.dart';

/// Lightweight descriptor passed from ProfilesScreen so the ledger can offer
/// 1-tap selection of currently connected SIM/eSIM profiles.
class ConnectedCardRef {
  const ConnectedCardRef({required this.iccid, required this.label});

  final String iccid;
  final String label;
}

/// Unified page for:
/// 1. Keep-alive & balance ledger (账本与资产)
/// 2. Chronological keep-alive calendar (保号日历)
/// 3. Service-to-number binding directory with migration history (服务绑定)
class CardLedgerPage extends StatefulWidget {
  const CardLedgerPage({
    super.key,
    this.connectedCards = const [],
    this.initialTab = 0,
    this.service,
  });

  final List<ConnectedCardRef> connectedCards;
  final int initialTab;
  final CardLedgerService? service;

  @override
  State<CardLedgerPage> createState() => _CardLedgerPageState();
}

class _CardLedgerPageState extends State<CardLedgerPage>
    with SingleTickerProviderStateMixin {
  late final CardLedgerService _ledger = widget.service ?? CardLedgerService();
  late final TabController _tabs = TabController(
    length: 3,
    vsync: this,
    initialIndex: widget.initialTab.clamp(0, 2),
  );
  final _bindingSearch = TextEditingController();

  List<ProfileLedgerEntry> _ledgers = const [];
  List<BoundServiceEntry> _bindings = const [];
  List<BindingHistoryEntry> _history = const [];
  bool _loading = true;

  static const _servicePresets = [
    ('Telegram', 'social'),
    ('WhatsApp', 'social'),
    ('PayPal', 'finance'),
    ('Wise', 'finance'),
    ('Revolut', 'finance'),
    ('OpenAI / ChatGPT', 'ai'),
    ('Claude', 'ai'),
    ('Apple ID', 'cloud'),
    ('Google', 'cloud'),
    ('银行 / 证券', 'finance'),
  ];

  static const _categoryLabels = {
    'social': '社交',
    'finance': '金融',
    'ai': 'AI 服务',
    'cloud': '云/账号',
    'shopping': '电商',
    'other': '其他',
  };

  @override
  void initState() {
    super.initState();
    _tabs.addListener(() {
      if (mounted) setState(() {});
    });
    _reload();
  }

  @override
  void dispose() {
    _tabs.dispose();
    _bindingSearch.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    setState(() => _loading = true);
    try {
      final results = await Future.wait([
        _ledger.listLedgers(),
        _ledger.listAllBindings(),
        _ledger.listBindingHistory(),
      ]);
      if (!mounted) return;
      setState(() {
        _ledgers = results[0] as List<ProfileLedgerEntry>;
        _bindings = results[1] as List<BoundServiceEntry>;
        _history = results[2] as List<BindingHistoryEntry>;
      });
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _labelForIccid(String iccid) {
    final norm = CardLedgerService.normalizeIccid(iccid);
    for (final l in _ledgers) {
      if (l.iccid == norm && (l.displayLabel?.isNotEmpty ?? false)) {
        return l.displayLabel!;
      }
    }
    for (final c in widget.connectedCards) {
      if (CardLedgerService.normalizeIccid(c.iccid) == norm) {
        return c.label;
      }
    }
    if (norm.length > 10) {
      return '${norm.substring(0, 6)}…${norm.substring(norm.length - 4)}';
    }
    return norm;
  }

  Future<void> _openLedgerDialog({ProfileLedgerEntry? existing}) async {
    final iccidCtrl = TextEditingController(text: existing?.iccid ?? '');
    final labelCtrl = TextEditingController(text: existing?.displayLabel ?? '');
    final phoneCtrl = TextEditingController(text: existing?.phoneNumber ?? '');
    final phone2Ctrl = TextEditingController(
      text: existing?.secondaryPhoneNumber ?? '',
    );
    final balanceCtrl = TextEditingController(
      text: existing?.balance?.toStringAsFixed(2) ?? '',
    );
    final currencyCtrl = TextEditingController(
      text: existing?.currency ?? 'GBP',
    );
    final costCtrl = TextEditingController(
      text: existing?.cycleCost?.toStringAsFixed(2) ?? '',
    );
    final daysCtrl = TextEditingController(
      text: existing?.cycleDays?.toString() ?? '180',
    );
    final methodCtrl = TextEditingController(
      text: existing?.keepaliveMethod ?? 'VoWiFi 发一条短信',
    );
    final notesCtrl = TextEditingController(text: existing?.notes ?? '');
    DateTime? nextExpiry = existing?.nextExpiry;
    String? error;

    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (context, setModal) => AlertDialog(
          title: Text(existing == null ? '新增号码/卡账本' : '编辑卡账本'),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (existing == null && widget.connectedCards.isNotEmpty) ...[
                    Text(
                      '快速填入当前读卡器中的卡片：',
                      style: Theme.of(context).textTheme.labelMedium,
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final c in widget.connectedCards)
                          ActionChip(
                            label: Text(c.label),
                            onPressed: () => setModal(() {
                              iccidCtrl.text = c.iccid;
                              if (labelCtrl.text.isEmpty) {
                                labelCtrl.text = c.label;
                              }
                            }),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                  ],
                  TextField(
                    controller: iccidCtrl,
                    enabled: existing == null,
                    decoration: const InputDecoration(
                      labelText: 'ICCID *',
                      hintText: '8944...',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: labelCtrl,
                    decoration: const InputDecoration(
                      labelText: '卡片名称（如：英国 VOXI / 3HK / Ultra Paygo）',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: phoneCtrl,
                          decoration: const InputDecoration(
                            labelText: '主手机号',
                            hintText: '+44 7...',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          controller: phone2Ctrl,
                          decoration: const InputDecoration(
                            labelText: '副号（如一卡双号）',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        flex: 2,
                        child: TextField(
                          controller: balanceCtrl,
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          decoration: const InputDecoration(
                            labelText: '当前余额',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          controller: currencyCtrl,
                          decoration: const InputDecoration(
                            labelText: '币种',
                            hintText: 'GBP/USD/HKD',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: costCtrl,
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          decoration: const InputDecoration(
                            labelText: '单次保号费用',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          controller: daysCtrl,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            labelText: '保号周期（天）',
                            hintText: '180 / 90 / 30',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: methodCtrl,
                    decoration: const InputDecoration(
                      labelText: '保号方式',
                      hintText: '如：每 180 天发短信 / 每月扣月租 / 充值 10 镑',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () async {
                            final cycle =
                                int.tryParse(daysCtrl.text.trim()) ?? 180;
                            final picked = await showDatePicker(
                              context: context,
                              initialDate:
                                  nextExpiry ??
                                  DateTime.now().add(Duration(days: cycle)),
                              firstDate: DateTime(2020),
                              lastDate: DateTime(2040),
                            );
                            if (picked != null) {
                              setModal(() => nextExpiry = picked);
                            }
                          },
                          icon: const Icon(Icons.calendar_today, size: 16),
                          label: Text(
                            nextExpiry == null
                                ? '设置下次保号截止日期'
                                : '下次到期: ${DateFormat('yyyy-MM-dd').format(nextExpiry!)}',
                          ),
                        ),
                      ),
                      if (nextExpiry != null)
                        IconButton(
                          onPressed: () => setModal(() => nextExpiry = null),
                          icon: const Icon(Icons.clear),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: notesCtrl,
                    maxLines: 2,
                    decoration: const InputDecoration(
                      labelText: '备注',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (error != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () async {
                final iccid = CardLedgerService.normalizeIccid(iccidCtrl.text);
                if (iccid.isEmpty) {
                  setModal(() => error = '请填写 ICCID');
                  return;
                }
                final now = DateTime.now().millisecondsSinceEpoch;
                final cycleDays = int.tryParse(daysCtrl.text.trim());
                final effectiveExpiry =
                    nextExpiry ??
                    (cycleDays != null && cycleDays > 0
                        ? CardLedgerService.computeNextExpiry(
                            cycleDays: cycleDays,
                            fromToday: true,
                          )
                        : null);
                await _ledger.upsertLedger(
                  ProfileLedgerEntry(
                    iccid: iccid,
                    displayLabel: labelCtrl.text.trim().isEmpty
                        ? null
                        : labelCtrl.text.trim(),
                    phoneNumber: phoneCtrl.text.trim().isEmpty
                        ? null
                        : phoneCtrl.text.trim(),
                    secondaryPhoneNumber: phone2Ctrl.text.trim().isEmpty
                        ? null
                        : phone2Ctrl.text.trim(),
                    balance: double.tryParse(balanceCtrl.text.trim()),
                    currency: currencyCtrl.text.trim().isEmpty
                        ? 'GBP'
                        : currencyCtrl.text.trim().toUpperCase(),
                    cycleCost: double.tryParse(costCtrl.text.trim()),
                    cycleDays: cycleDays,
                    lastKeepaliveMs: existing?.lastKeepaliveMs,
                    nextExpiryMs: effectiveExpiry?.millisecondsSinceEpoch,
                    keepaliveMethod: methodCtrl.text.trim().isEmpty
                        ? null
                        : methodCtrl.text.trim(),
                    notes: notesCtrl.text.trim().isEmpty
                        ? null
                        : notesCtrl.text.trim(),
                    updatedAtMs: now,
                  ),
                );
                if (dialogCtx.mounted) Navigator.of(dialogCtx).pop(true);
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );

    for (final c in [
      iccidCtrl,
      labelCtrl,
      phoneCtrl,
      phone2Ctrl,
      balanceCtrl,
      currencyCtrl,
      costCtrl,
      daysCtrl,
      methodCtrl,
      notesCtrl,
    ]) {
      c.dispose();
    }
    if (saved == true) await _reload();
  }

  Future<void> _confirmKeepAlive(ProfileLedgerEntry entry) async {
    var fromToday = true;
    var deductCost =
        entry.cycleCost != null &&
        entry.cycleCost! > 0 &&
        entry.balance != null;
    final cycle = entry.cycleDays ?? 180;

    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (context, setModal) {
          final previewDate = CardLedgerService.computeNextExpiry(
            currentExpiry: entry.nextExpiry,
            cycleDays: cycle,
            fromToday: fromToday,
          );
          return AlertDialog(
            title: const Text('确认已完成本次保号'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '卡片：${entry.displayLabel ?? entry.iccid}（周期 $cycle 天）',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                const SizedBox(height: 10),
                RadioGroup<bool>(
                  groupValue: fromToday,
                  onChanged: (v) => setModal(() => fromToday = v ?? true),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      RadioListTile<bool>(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: const Text('从今天起顺延'),
                        subtitle: Text(
                          '适用于发短信/通话后重新计时的运营商（如 VOXI/giffgaff）',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        value: true,
                      ),
                      if (entry.nextExpiry != null)
                        RadioListTile<bool>(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: const Text('按原到期日顺延'),
                          subtitle: Text(
                            '适用于按月/按年续期叠加有效期的套餐',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                          value: false,
                        ),
                    ],
                  ),
                ),
                if (entry.cycleCost != null &&
                    entry.cycleCost! > 0 &&
                    entry.balance != null)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      '从余额中扣除本次费用 (${entry.currency} ${entry.cycleCost!.toStringAsFixed(2)})',
                    ),
                    value: deductCost,
                    onChanged: (v) => setModal(() => deductCost = v ?? false),
                  ),
                const SizedBox(height: 8),
                Text(
                  '更新后下次到期日：${DateFormat('yyyy-MM-dd').format(previewDate)}',
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogCtx).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialogCtx).pop(true),
                child: const Text('确认已保号'),
              ),
            ],
          );
        },
      ),
    );

    if (ok == true) {
      await _ledger.markKeepAliveDone(
        entry.iccid,
        fromToday: fromToday,
        deductedCost: deductCost ? entry.cycleCost : null,
      );
      await _reload();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已更新「${entry.displayLabel ?? entry.iccid}」保号日期')),
      );
    }
  }

  Future<void> _openBindingDialog({BoundServiceEntry? existing}) async {
    final serviceCtrl = TextEditingController(
      text: existing?.serviceName ?? '',
    );
    final accountCtrl = TextEditingController(
      text: existing?.accountHint ?? '',
    );
    final iccidCtrl = TextEditingController(
      text:
          existing?.iccid ??
          (_ledgers.isNotEmpty
              ? _ledgers.first.iccid
              : (widget.connectedCards.isNotEmpty
                    ? widget.connectedCards.first.iccid
                    : '')),
    );
    final phoneCtrl = TextEditingController(
      text:
          existing?.phoneNumber ??
          (_ledgers.isNotEmpty ? (_ledgers.first.phoneNumber ?? '') : ''),
    );
    final notesCtrl = TextEditingController(text: existing?.notes ?? '');
    var category = existing?.category ?? 'other';
    String? error;

    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (context, setModal) => AlertDialog(
          title: Text(existing == null ? '登记服务绑定' : '编辑服务绑定'),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (existing == null) ...[
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final preset in _servicePresets)
                          ActionChip(
                            label: Text(preset.$1),
                            onPressed: () => setModal(() {
                              serviceCtrl.text = preset.$1;
                              category = preset.$2;
                            }),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                  ],
                  TextField(
                    controller: serviceCtrl,
                    decoration: const InputDecoration(
                      labelText: '绑定服务/App 名称 *',
                      hintText: '如 Telegram / Wise / OpenAI',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: accountCtrl,
                    decoration: const InputDecoration(
                      labelText: '账号标识（邮箱/用户名，可选）',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (_ledgers.isNotEmpty || widget.connectedCards.isNotEmpty) ...[
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final l in _ledgers)
                          ActionChip(
                            label: Text(l.displayLabel ?? l.iccid),
                            onPressed: () => setModal(() {
                              iccidCtrl.text = l.iccid;
                              if (l.phoneNumber != null) {
                                phoneCtrl.text = l.phoneNumber!;
                              }
                            }),
                          ),
                        for (final c in widget.connectedCards)
                          if (!_ledgers.any(
                            (l) =>
                                l.iccid ==
                                CardLedgerService.normalizeIccid(c.iccid),
                          ))
                            ActionChip(
                              label: Text(c.label),
                              onPressed: () => setModal(() {
                                iccidCtrl.text = c.iccid;
                              }),
                            ),
                      ],
                    ),
                    const SizedBox(height: 8),
                  ],
                  TextField(
                    controller: iccidCtrl,
                    decoration: const InputDecoration(
                      labelText: '绑定卡 ICCID *',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: phoneCtrl,
                    decoration: const InputDecoration(
                      labelText: '绑定号码（可选）',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String>(
                    initialValue: category,
                    decoration: const InputDecoration(
                      labelText: '服务分类',
                      border: OutlineInputBorder(),
                    ),
                    items: [
                      for (final e in _categoryLabels.entries)
                        DropdownMenuItem(value: e.key, child: Text(e.value)),
                    ],
                    onChanged: (v) => setModal(() => category = v ?? 'other'),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: notesCtrl,
                    maxLines: 2,
                    decoration: const InputDecoration(
                      labelText: '备注（如 2FA 恢复码位置）',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (error != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () async {
                final svc = serviceCtrl.text.trim();
                final iccid = CardLedgerService.normalizeIccid(iccidCtrl.text);
                if (svc.isEmpty || iccid.isEmpty) {
                  setModal(() => error = '请填写服务名称和绑定卡 ICCID');
                  return;
                }
                final now = DateTime.now().millisecondsSinceEpoch;
                if (existing == null) {
                  await _ledger.addBinding(
                    BoundServiceEntry(
                      iccid: iccid,
                      phoneNumber: phoneCtrl.text.trim().isEmpty
                          ? null
                          : phoneCtrl.text.trim(),
                      serviceName: svc,
                      accountHint: accountCtrl.text.trim().isEmpty
                          ? null
                          : accountCtrl.text.trim(),
                      category: category,
                      notes: notesCtrl.text.trim().isEmpty
                          ? null
                          : notesCtrl.text.trim(),
                      createdAtMs: now,
                      updatedAtMs: now,
                    ),
                  );
                } else {
                  await _ledger.updateBinding(
                    existing.copyWith(
                      iccid: iccid,
                      phoneNumber: phoneCtrl.text.trim().isEmpty
                          ? null
                          : phoneCtrl.text.trim(),
                      serviceName: svc,
                      accountHint: accountCtrl.text.trim().isEmpty
                          ? null
                          : accountCtrl.text.trim(),
                      category: category,
                      notes: notesCtrl.text.trim().isEmpty
                          ? null
                          : notesCtrl.text.trim(),
                    ),
                  );
                }
                if (dialogCtx.mounted) Navigator.of(dialogCtx).pop(true);
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );

    for (final c in [serviceCtrl, accountCtrl, iccidCtrl, phoneCtrl, notesCtrl]) {
      c.dispose();
    }
    if (saved == true) await _reload();
  }

  Future<void> _openMigrateDialog(BoundServiceEntry entry) async {
    if (entry.id == null) return;
    final toIccidCtrl = TextEditingController();
    final toPhoneCtrl = TextEditingController();
    final noteCtrl = TextEditingController();

    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: Text('换绑「${entry.serviceName}」'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('原卡：${_labelForIccid(entry.iccid)}'),
              const SizedBox(height: 10),
              if (_ledgers.isNotEmpty) ...[
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final l in _ledgers)
                      if (l.iccid != entry.iccid)
                        ActionChip(
                          label: Text(l.displayLabel ?? l.iccid),
                          onPressed: () {
                            toIccidCtrl.text = l.iccid;
                            if (l.phoneNumber != null) {
                              toPhoneCtrl.text = l.phoneNumber!;
                            }
                          },
                        ),
                  ],
                ),
                const SizedBox(height: 8),
              ],
              TextField(
                controller: toIccidCtrl,
                decoration: const InputDecoration(
                  labelText: '目标卡 ICCID *',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: toPhoneCtrl,
                decoration: const InputDecoration(
                  labelText: '目标号码（可选）',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: noteCtrl,
                decoration: const InputDecoration(
                  labelText: '换绑原因备注',
                  hintText: '如：旧卡停机前迁移 2FA',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () async {
              final target = CardLedgerService.normalizeIccid(toIccidCtrl.text);
              if (target.isEmpty) return;
              await _ledger.migrateBinding(
                bindingId: entry.id!,
                toIccid: target,
                toPhoneNumber: toPhoneCtrl.text.trim().isEmpty
                    ? null
                    : toPhoneCtrl.text.trim(),
                note: noteCtrl.text.trim().isEmpty
                    ? null
                    : noteCtrl.text.trim(),
              );
              if (dialogCtx.mounted) Navigator.of(dialogCtx).pop(true);
            },
            child: const Text('确认换绑'),
          ),
        ],
      ),
    );

    toIccidCtrl.dispose();
    toPhoneCtrl.dispose();
    noteCtrl.dispose();
    if (ok == true) await _reload();
  }

  void _showHistorySheet() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '服务换绑审计记录',
              style: Theme.of(ctx).textTheme.titleMedium,
            ),
            const SizedBox(height: 10),
            if (_history.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Text('暂无换绑历史', textAlign: TextAlign.center),
              )
            else
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: _history.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (_, idx) {
                    final h = _history[idx];
                    final dt = DateTime.fromMillisecondsSinceEpoch(
                      h.changedAtMs,
                    );
                    return ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(h.serviceName),
                      subtitle: Text(
                        '${_labelForIccid(h.fromIccid)} → ${_labelForIccid(h.toIccid)}'
                        '${h.note != null ? '\n${h.note}' : ''}',
                      ),
                      trailing: Text(
                        DateFormat('MM-dd HH:mm').format(dt),
                        style: Theme.of(ctx).textTheme.bodySmall,
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final summary = CardLedgerService.summarize(_ledgers, _bindings);

    return Scaffold(
      appBar: AppBar(
        title: const Text('保号账本与服务绑定'),
        actions: [
          if (_tabs.index == 2)
            IconButton(
              tooltip: '换绑记录',
              icon: const Icon(Icons.history_rounded),
              onPressed: _showHistorySheet,
            ),
        ],
        bottom: TabBar(
          controller: _tabs,
          tabs: const [
            Tab(icon: Icon(Icons.account_balance_wallet_outlined), text: '账本资产'),
            Tab(icon: Icon(Icons.calendar_month_outlined), text: '保号日历'),
            Tab(icon: Icon(Icons.link_rounded), text: '服务绑定'),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _tabs.index == 2 ? _openBindingDialog : _openLedgerDialog,
        icon: const Icon(Icons.add),
        label: Text(_tabs.index == 2 ? '登记绑定' : '新增卡账本'),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : TabBarView(
              controller: _tabs,
              children: [
                _buildAssetsTab(summary),
                _buildCalendarTab(),
                _buildBindingsTab(),
              ],
            ),
    );
  }

  Widget _buildAssetsTab(LedgerSummary summary) {
    final theme = Theme.of(context);
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 88),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '资产与保号总览',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  children: [
                    _metricChip('在管卡数', '${summary.totalCards} 张', null),
                    _metricChip('已绑定服务', '${summary.totalBindings} 项', null),
                    if (summary.expiredCount > 0)
                      _metricChip(
                        '已过期',
                        '${summary.expiredCount} 张',
                        theme.colorScheme.error,
                      ),
                    _metricChip(
                      '7 天内到期',
                      '${summary.expiring7DaysCount} 张',
                      summary.expiring7DaysCount > 0 ? Colors.orange : null,
                    ),
                    _metricChip('30 天内到期', '${summary.expiring30DaysCount} 张', null),
                  ],
                ),
                if (summary.balanceByCurrency.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    '总余额：${summary.balanceByCurrency.entries.map((e) => '${e.key} ${e.value.toStringAsFixed(2)}').join('  ·  ')}',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
                if (summary.estimatedMonthlyCostByCurrency.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    '月均保号成本估算：${summary.estimatedMonthlyCostByCurrency.entries.map((e) => '${e.key} ${e.value.toStringAsFixed(2)}/月').join('  ·  ')}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        if (_ledgers.isEmpty)
          const Padding(
            padding: EdgeInsets.all(32),
            child: Text(
              '还没有记录任何保号账本。\n点击右下角「新增卡账本」录入 VOXI、giffgaff、3HK、Ultra Paygo 等号码的余额与保号周期。',
              textAlign: TextAlign.center,
            ),
          )
        else
          for (final entry in _ledgers) _buildLedgerCard(entry),
      ],
    );
  }

  Widget _buildLedgerCard(ProfileLedgerEntry entry) {
    final theme = Theme.of(context);
    final days = entry.daysUntilExpiry();
    final boundCount = _bindings.where((b) => b.iccid == entry.iccid).length;
    final urgencyColor = days == null
        ? null
        : (days < 0
              ? theme.colorScheme.error
              : (days <= 7 ? Colors.orange : Colors.green));

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    entry.displayLabel ?? entry.iccid,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (days != null)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: urgencyColor!.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      days < 0
                          ? '已过期 ${-days} 天'
                          : (days == 0 ? '今日到期' : '剩余 $days 天'),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: urgencyColor,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'ICCID: ${entry.iccid}'
              '${entry.phoneNumber != null ? '  ·  ${entry.phoneNumber}' : ''}'
              '${entry.secondaryPhoneNumber != null ? ' / ${entry.secondaryPhoneNumber}' : ''}',
              style: theme.textTheme.bodySmall?.copyWith(
                fontFamily: 'monospace',
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (entry.balance != null)
                  _metricChip(
                    '余额',
                    '${entry.currency} ${entry.balance!.toStringAsFixed(2)}',
                    null,
                  ),
                if (entry.cycleDays != null)
                  _metricChip(
                    '周期',
                    '${entry.cycleDays} 天${entry.cycleCost != null ? ' / ${entry.currency} ${entry.cycleCost!.toStringAsFixed(2)}' : ''}',
                    null,
                  ),
                if (entry.nextExpiry != null)
                  _metricChip(
                    '下次截止',
                    DateFormat('yyyy-MM-dd').format(entry.nextExpiry!),
                    urgencyColor,
                  ),
                if (boundCount > 0)
                  _metricChip('已绑服务', '$boundCount 项', theme.colorScheme.primary),
              ],
            ),
            if (entry.keepaliveMethod != null &&
                entry.keepaliveMethod!.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                '保号方式：${entry.keepaliveMethod}',
                style: theme.textTheme.bodySmall,
              ),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                FilledButton.tonalIcon(
                  onPressed: () => _confirmKeepAlive(entry),
                  icon: const Icon(Icons.check_circle_outline, size: 18),
                  label: const Text('标记已保号'),
                ),
                OutlinedButton.icon(
                  onPressed: () => _openLedgerDialog(existing: entry),
                  icon: const Icon(Icons.edit_outlined, size: 16),
                  label: const Text('编辑'),
                ),
                TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: theme.colorScheme.error,
                  ),
                  onPressed: () async {
                    await _ledger.deleteLedger(entry.iccid);
                    await _reload();
                  },
                  child: const Text('删除'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCalendarTab() {
    final buckets = <String, List<ProfileLedgerEntry>>{
      '已过期（请立即处理）': [],
      '7 天内到期': [],
      '30 天内到期': [],
      '30 天以上': [],
      '未设置保号到期日': [],
    };
    for (final e in _ledgers) {
      final d = e.daysUntilExpiry();
      if (d == null) {
        buckets['未设置保号到期日']!.add(e);
      } else if (d < 0) {
        buckets['已过期（请立即处理）']!.add(e);
      } else if (d <= 7) {
        buckets['7 天内到期']!.add(e);
      } else if (d <= 30) {
        buckets['30 天内到期']!.add(e);
      } else {
        buckets['30 天以上']!.add(e);
      }
    }

    final nonEmpty = buckets.entries.where((e) => e.value.isNotEmpty).toList();
    if (nonEmpty.isEmpty) {
      return const Center(child: Text('暂无保号排期，请先在「账本资产」中添加卡片。'));
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 88),
      children: [
        for (final section in nonEmpty) ...[
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              '${section.key} (${section.value.length})',
              style: Theme.of(
                context,
              ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          for (final entry in section.value)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: ListTile(
                title: Text(entry.displayLabel ?? entry.iccid),
                subtitle: Text(
                  '${entry.nextExpiry != null ? DateFormat('yyyy-MM-dd').format(entry.nextExpiry!) : '无截止日'}'
                  '${entry.keepaliveMethod != null ? '  ·  ${entry.keepaliveMethod}' : ''}',
                ),
                trailing: FilledButton.tonal(
                  onPressed: () => _confirmKeepAlive(entry),
                  child: const Text('已保号'),
                ),
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildBindingsTab() {
    final query = _bindingSearch.text.trim().toLowerCase();
    final visible = _bindings.where((b) {
      if (query.isEmpty) return true;
      return b.serviceName.toLowerCase().contains(query) ||
          (b.accountHint?.toLowerCase().contains(query) ?? false) ||
          (b.phoneNumber?.toLowerCase().contains(query) ?? false) ||
          b.iccid.toLowerCase().contains(query) ||
          _labelForIccid(b.iccid).toLowerCase().contains(query);
    }).toList();

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: TextField(
            controller: _bindingSearch,
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search),
              hintText: '搜索服务（Telegram / Wise / OpenAI）、号码或 ICCID…',
              isDense: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            onChanged: (_) => setState(() {}),
          ),
        ),
        Expanded(
          child: visible.isEmpty
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                      '暂无服务绑定记录。\n登记 Telegram / PayPal / Wise / OpenAI 等账号对应的 ICCID 后，删除 eSIM 时会自动弹出防误删提醒。',
                      textAlign: TextAlign.center,
                    ),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 88),
                  itemCount: visible.length,
                  itemBuilder: (_, idx) {
                    final b = visible[idx];
                    return Card(
                      margin: const EdgeInsets.only(bottom: 10),
                      child: ListTile(
                        title: Row(
                          children: [
                            Expanded(
                              child: Text(
                                b.serviceName,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: Theme.of(
                                  context,
                                ).colorScheme.secondaryContainer,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                _categoryLabels[b.category] ?? '其他',
                                style: Theme.of(context).textTheme.labelSmall,
                              ),
                            ),
                          ],
                        ),
                        subtitle: Text(
                          '卡：${_labelForIccid(b.iccid)}'
                          '${b.phoneNumber != null ? ' (${b.phoneNumber})' : ''}'
                          '${b.accountHint != null ? '\n账号：${b.accountHint}' : ''}'
                          '${b.notes != null ? '\n备注：${b.notes}' : ''}',
                        ),
                        isThreeLine: true,
                        trailing: PopupMenuButton<String>(
                          onSelected: (action) async {
                            if (action == 'edit') {
                              await _openBindingDialog(existing: b);
                            } else if (action == 'migrate') {
                              await _openMigrateDialog(b);
                            } else if (action == 'delete' && b.id != null) {
                              await _ledger.deleteBinding(b.id!);
                              await _reload();
                            }
                          },
                          itemBuilder: (_) => const [
                            PopupMenuItem(
                              value: 'migrate',
                              child: Text('换绑到另一张卡'),
                            ),
                            PopupMenuItem(value: 'edit', child: Text('编辑')),
                            PopupMenuItem(value: 'delete', child: Text('删除')),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _metricChip(String label, String value, Color? color) {
    final theme = Theme.of(context);
    final fg = color ?? theme.colorScheme.onSurfaceVariant;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: fg.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        '$label: $value',
        style: theme.textTheme.labelSmall?.copyWith(
          color: fg,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
