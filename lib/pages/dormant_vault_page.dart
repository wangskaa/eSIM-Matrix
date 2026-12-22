import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../services/card_vault_service.dart';
import '../services/profile_size_prediction_service.dart';
import '../utils/size_formatter.dart';

/// Vault page for storing unactivated ("dormant") eSIM LPA activation codes,
/// importing codes from the clipboard, predicting required NVRAM size, and
/// launching 1-tap installation into a connected eUICC reader.
class DormantVaultPage extends StatefulWidget {
  const DormantVaultPage({
    super.key,
    this.onInstallLpa,
    this.currentEid,
    this.freeNvramBytes,
    this.service,
  });

  /// Callback invoked when the user taps "写入读卡器". Should return `true`
  /// when the eSIM download succeeded so the vault entry can be marked installed.
  final Future<bool> Function(String lpaCode)? onInstallLpa;
  final String? currentEid;
  final int? freeNvramBytes;
  final CardVaultService? service;

  @override
  State<DormantVaultPage> createState() => _DormantVaultPageState();
}

class _DormantVaultPageState extends State<DormantVaultPage> {
  late final CardVaultService _vault = widget.service ?? CardVaultService();
  final ProfileSizePredictionService _sizeService =
      ProfileSizePredictionService();
  final _searchController = TextEditingController();

  List<DormantEsimEntry> _entries = const [];
  bool _loading = true;
  String _filter = DormantEsimEntry.statusDormant; // 'dormant' | 'installed' | 'all'

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    await _sizeService.ensureLoaded();
    await _reload();
  }

  Future<void> _reload() async {
    setState(() => _loading = true);
    try {
      final rows = await _vault.listEntries();
      if (!mounted) return;
      setState(() => _entries = rows);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  List<DormantEsimEntry> get _filteredEntries {
    final query = _searchController.text.trim().toLowerCase();
    return _entries.where((e) {
      if (_filter != 'all' && e.status != _filter) return false;
      if (query.isEmpty) return true;
      return e.nickname.toLowerCase().contains(query) ||
          e.smdpAddress.toLowerCase().contains(query) ||
          (e.carrierName?.toLowerCase().contains(query) ?? false) ||
          (e.countryCode?.toLowerCase().contains(query) ?? false) ||
          (e.sourceNote?.toLowerCase().contains(query) ?? false) ||
          (e.notes?.toLowerCase().contains(query) ?? false);
    }).toList();
  }

  Future<void> _importFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    final parsedList = LpaClipboardParser.parseAll(text);
    if (!mounted) return;
    if (parsedList.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('剪贴板中未检测到有效的 LPA:1\$ 激活码或 SM-DP+/激活码文本'),
        ),
      );
      return;
    }

    if (parsedList.length == 1) {
      await _openEditDialog(prefill: parsedList.first);
      return;
    }

    // Batch import multiple LPA codes found in clipboard.
    var imported = 0;
    var skipped = 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final parsed in parsedList) {
      final existing = await _vault.findByLpa(parsed.canonical);
      if (existing != null) {
        skipped++;
        continue;
      }
      final inferredCarrier = _sizeService.inferCarrierForSmdp(
        parsed.smdpAddress,
      );
      final predictedSize = _sizeService.predictSize(
        eid: widget.currentEid,
        smdpAddress: parsed.smdpAddress,
        serviceProviderName: inferredCarrier,
      );
      await _vault.addEntry(
        DormantEsimEntry(
          nickname: inferredCarrier ?? parsed.smdpAddress,
          lpaCode: parsed.canonical,
          smdpAddress: parsed.smdpAddress,
          matchingId: parsed.matchingId,
          smdpOid: parsed.smdpOid,
          confirmationCode: parsed.confirmationCodeHint,
          carrierName: inferredCarrier,
          predictedSizeBytes: predictedSize,
          createdAtMs: now,
          updatedAtMs: now,
        ),
      );
      imported++;
    }
    await _reload();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已批量导入 $imported 张待激活 eSIM（跳过重复 $skipped 张）')),
    );
  }

  Future<void> _openEditDialog({
    DormantEsimEntry? existing,
    ParsedLpaCode? prefill,
  }) async {
    final initialLpa = existing?.lpaCode ?? prefill?.canonical ?? '';
    final inferredCarrier =
        existing?.carrierName ??
        (prefill != null
            ? _sizeService.inferCarrierForSmdp(prefill.smdpAddress)
            : null);

    final lpaController = TextEditingController(text: initialLpa);
    final nameController = TextEditingController(
      text: existing?.nickname ?? inferredCarrier ?? prefill?.smdpAddress ?? '',
    );
    final carrierController = TextEditingController(
      text: inferredCarrier ?? '',
    );
    final countryController = TextEditingController(
      text: existing?.countryCode ?? '',
    );
    final sourceController = TextEditingController(
      text: existing?.sourceNote ?? '',
    );
    final priceController = TextEditingController(
      text: existing?.purchasePrice?.toStringAsFixed(2) ?? '',
    );
    final currencyController = TextEditingController(
      text: existing?.currency ?? 'USD',
    );
    final ccController = TextEditingController(
      text: existing?.confirmationCode ?? prefill?.confirmationCodeHint ?? '',
    );
    final notesController = TextEditingController(text: existing?.notes ?? '');
    DateTime? activateBy = existing?.activateBy;
    String? errorText;

    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setModalState) {
          final parsed = LpaClipboardParser.parse(lpaController.text);
          final predictedSize = parsed == null
              ? existing?.predictedSizeBytes
              : _sizeService.predictSize(
                  eid: widget.currentEid,
                  smdpAddress: parsed.smdpAddress,
                  serviceProviderName: carrierController.text.trim().isEmpty
                      ? null
                      : carrierController.text.trim(),
                );

          return AlertDialog(
            title: Text(existing == null ? '添加待激活 eSIM' : '编辑 eSIM 记录'),
            content: SizedBox(
              width: 460,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      controller: lpaController,
                      maxLines: 3,
                      decoration: InputDecoration(
                        labelText: 'LPA 激活码（支持粘贴整段订单邮件自动提取）',
                        hintText: 'LPA:1\$smdp.example.com\$MATCHING_ID',
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          tooltip: '粘贴',
                          icon: const Icon(Icons.content_paste_rounded),
                          onPressed: () async {
                            final clip = await Clipboard.getData(
                              Clipboard.kTextPlain,
                            );
                            if (clip?.text == null) return;
                            final extracted = LpaClipboardParser.parse(
                              clip!.text!,
                            );
                            setModalState(() {
                              lpaController.text =
                                  extracted?.canonical ?? clip.text!.trim();
                              if (extracted != null) {
                                final carrier = _sizeService
                                    .inferCarrierForSmdp(extracted.smdpAddress);
                                if (carrierController.text.isEmpty &&
                                    carrier != null) {
                                  carrierController.text = carrier;
                                }
                                if (nameController.text.isEmpty) {
                                  nameController.text =
                                      carrier ?? extracted.smdpAddress;
                                }
                              }
                            });
                          },
                        ),
                      ),
                      onChanged: (_) => setModalState(() => errorText = null),
                    ),
                    if (parsed != null) ...[
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Theme.of(
                            context,
                          ).colorScheme.primaryContainer.withValues(alpha: 0.4),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          'SM-DP+: ${parsed.smdpAddress}\n'
                          'Matching ID: ${parsed.matchingId.isEmpty ? "(空)" : parsed.matchingId}'
                          '${predictedSize != null ? '\n预估占用空间: ${SizeFormatter.format(predictedSize)}' : ''}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    TextField(
                      controller: nameController,
                      decoration: const InputDecoration(
                        labelText: '备注名称',
                        hintText: '如：英国 VOXI 备用卡 / 3HK 365天流量',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          flex: 2,
                          child: TextField(
                            controller: carrierController,
                            decoration: const InputDecoration(
                              labelText: '运营商',
                              border: OutlineInputBorder(),
                            ),
                            onChanged: (_) => setModalState(() {}),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            controller: countryController,
                            decoration: const InputDecoration(
                              labelText: '国家/地区',
                              hintText: 'UK/HK/US',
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
                            controller: priceController,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                            ),
                            decoration: const InputDecoration(
                              labelText: '购入价格（可选）',
                              border: OutlineInputBorder(),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            controller: currencyController,
                            decoration: const InputDecoration(
                              labelText: '币种',
                              hintText: 'GBP/USD',
                              border: OutlineInputBorder(),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: sourceController,
                      decoration: const InputDecoration(
                        labelText: '购买渠道 / 订单号（可选）',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: ccController,
                      decoration: const InputDecoration(
                        labelText: 'Confirmation Code（若需要）',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () async {
                              final picked = await showDatePicker(
                                context: context,
                                initialDate:
                                    activateBy ??
                                    DateTime.now().add(
                                      const Duration(days: 90),
                                    ),
                                firstDate: DateTime(2020),
                                lastDate: DateTime(2040),
                              );
                              if (picked != null) {
                                setModalState(() => activateBy = picked);
                              }
                            },
                            icon: const Icon(Icons.event_outlined, size: 18),
                            label: Text(
                              activateBy == null
                                  ? '设置最晚激活日期'
                                  : '最晚激活: ${DateFormat('yyyy-MM-dd').format(activateBy!)}',
                            ),
                          ),
                        ),
                        if (activateBy != null)
                          IconButton(
                            tooltip: '清除日期',
                            onPressed: () =>
                                setModalState(() => activateBy = null),
                            icon: const Icon(Icons.clear),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: notesController,
                      maxLines: 2,
                      decoration: const InputDecoration(
                        labelText: '备注',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    if (errorText != null) ...[
                      const SizedBox(height: 10),
                      Text(
                        errorText!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () async {
                  final valid = LpaClipboardParser.parse(lpaController.text);
                  if (valid == null) {
                    setModalState(
                      () => errorText = '未识别到有效的 LPA 激活码，请检查 SM-DP+ 域名格式。',
                    );
                    return;
                  }
                  final now = DateTime.now().millisecondsSinceEpoch;
                  final price = double.tryParse(priceController.text.trim());
                  final carrier = carrierController.text.trim();
                  final nickname = nameController.text.trim().isEmpty
                      ? (carrier.isNotEmpty ? carrier : valid.smdpAddress)
                      : nameController.text.trim();
                  final size = _sizeService.predictSize(
                    eid: widget.currentEid,
                    smdpAddress: valid.smdpAddress,
                    serviceProviderName: carrier.isEmpty ? null : carrier,
                  );

                  if (existing == null) {
                    await _vault.addEntry(
                      DormantEsimEntry(
                        nickname: nickname,
                        lpaCode: valid.canonical,
                        smdpAddress: valid.smdpAddress,
                        matchingId: valid.matchingId,
                        smdpOid: valid.smdpOid,
                        confirmationCode: ccController.text.trim().isEmpty
                            ? null
                            : ccController.text.trim(),
                        carrierName: carrier.isEmpty ? null : carrier,
                        countryCode: countryController.text.trim().isEmpty
                            ? null
                            : countryController.text.trim().toUpperCase(),
                        sourceNote: sourceController.text.trim().isEmpty
                            ? null
                            : sourceController.text.trim(),
                        purchasePrice: price,
                        currency: currencyController.text.trim().isEmpty
                            ? 'USD'
                            : currencyController.text.trim().toUpperCase(),
                        activateByMs: activateBy?.millisecondsSinceEpoch,
                        predictedSizeBytes: size,
                        notes: notesController.text.trim().isEmpty
                            ? null
                            : notesController.text.trim(),
                        createdAtMs: now,
                        updatedAtMs: now,
                      ),
                    );
                  } else {
                    await _vault.updateEntry(
                      existing.copyWith(
                        nickname: nickname,
                        lpaCode: valid.canonical,
                        smdpAddress: valid.smdpAddress,
                        matchingId: valid.matchingId,
                        smdpOid: valid.smdpOid,
                        confirmationCode: ccController.text.trim().isEmpty
                            ? null
                            : ccController.text.trim(),
                        carrierName: carrier.isEmpty ? null : carrier,
                        countryCode: countryController.text.trim().isEmpty
                            ? null
                            : countryController.text.trim().toUpperCase(),
                        sourceNote: sourceController.text.trim().isEmpty
                            ? null
                            : sourceController.text.trim(),
                        purchasePrice: price,
                        clearPurchasePrice: price == null,
                        currency: currencyController.text.trim().isEmpty
                            ? 'USD'
                            : currencyController.text.trim().toUpperCase(),
                        activateByMs: activateBy?.millisecondsSinceEpoch,
                        clearActivateBy: activateBy == null,
                        predictedSizeBytes: size ?? existing.predictedSizeBytes,
                        notes: notesController.text.trim().isEmpty
                            ? null
                            : notesController.text.trim(),
                      ),
                    );
                  }
                  if (dialogContext.mounted) {
                    Navigator.of(dialogContext).pop(true);
                  }
                },
                child: const Text('保存'),
              ),
            ],
          );
        },
      ),
    );

    for (final c in [
      lpaController,
      nameController,
      carrierController,
      countryController,
      sourceController,
      priceController,
      currencyController,
      ccController,
      notesController,
    ]) {
      c.dispose();
    }

    if (saved == true) {
      await _reload();
    }
  }

  Future<void> _installEntry(DormantEsimEntry entry) async {
    if (widget.onInstallLpa == null) {
      await Clipboard.setData(ClipboardData(text: entry.lpaCode));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('当前未连接可写入的 eUICC 读卡器，已将 LPA 激活码复制到剪贴板。'),
        ),
      );
      return;
    }

    final ok = await widget.onInstallLpa!(entry.lpaCode);
    if (ok && entry.id != null) {
      await _vault.markInstalled(entry.id!);
      await _reload();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已将「${entry.nickname}」标记为已写入读卡器')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dormantCount = _entries.where((e) => e.isDormant).length;
    final installedCount = _entries.where((e) => e.isInstalled).length;
    final visible = _filteredEntries;

    return Scaffold(
      appBar: AppBar(
        title: const Text('未启用 eSIM / LPA 卡片库'),
        actions: [
          IconButton(
            tooltip: '从剪贴板智能识别 LPA',
            icon: const Icon(Icons.content_paste_go_rounded),
            onPressed: _importFromClipboard,
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _openEditDialog(),
        icon: const Icon(Icons.add),
        label: const Text('录入 LPA'),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _searchController,
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.search),
                    hintText: '搜索昵称、运营商、SM-DP+ 域名、渠道或备注…',
                    isDense: true,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    suffixIcon: _searchController.text.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.clear),
                            onPressed: () {
                              _searchController.clear();
                              setState(() {});
                            },
                          ),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    ChoiceChip(
                      label: Text('待激活 ($dormantCount)'),
                      selected: _filter == DormantEsimEntry.statusDormant,
                      onSelected: (_) => setState(
                        () => _filter = DormantEsimEntry.statusDormant,
                      ),
                    ),
                    ChoiceChip(
                      label: Text('已写入 ($installedCount)'),
                      selected: _filter == DormantEsimEntry.statusInstalled,
                      onSelected: (_) => setState(
                        () => _filter = DormantEsimEntry.statusInstalled,
                      ),
                    ),
                    ChoiceChip(
                      label: Text('全部 (${_entries.length})'),
                      selected: _filter == 'all',
                      onSelected: (_) => setState(() => _filter = 'all'),
                    ),
                    ActionChip(
                      avatar: const Icon(Icons.content_paste_rounded, size: 16),
                      label: const Text('剪贴板一键导入'),
                      onPressed: _importFromClipboard,
                    ),
                  ],
                ),
                if (widget.freeNvramBytes != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    '当前读卡器剩余可用 NVRAM：${SizeFormatter.format(widget.freeNvramBytes!)}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.primary,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ],
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : visible.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.inventory_2_outlined,
                            size: 56,
                            color: theme.colorScheme.outline,
                          ),
                          const SizedBox(height: 12),
                          Text(
                            _filter == DormantEsimEntry.statusDormant
                                ? '暂无未激活的 eSIM 囤卡'
                                : '暂无符合条件的记录',
                            style: theme.textTheme.titleMedium,
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '可以把已购未激活的 LPA:1\$ 激活码或整封订单邮件复制到剪贴板，点右上角一键识别入库。',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 88),
                    itemCount: visible.length,
                    itemBuilder: (context, index) =>
                        _buildEntryCard(visible[index]),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildEntryCard(DormantEsimEntry entry) {
    final theme = Theme.of(context);
    final daysLeft = entry.daysUntilDeadline();
    final freeBytes = widget.freeNvramBytes;
    final sizeBytes = entry.predictedSizeBytes;
    final fitsFreeSpace =
        freeBytes != null && sizeBytes != null ? sizeBytes <= freeBytes : null;

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    entry.nickname,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: entry.isDormant
                        ? theme.colorScheme.primaryContainer
                        : theme.colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    entry.isDormant ? '待激活' : '已写入',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: entry.isDormant
                          ? theme.colorScheme.onPrimaryContainer
                          : theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'SM-DP+: ${entry.smdpAddress}',
              style: theme.textTheme.bodySmall?.copyWith(
                fontFamily: 'monospace',
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (entry.carrierName != null && entry.carrierName!.isNotEmpty)
                  _badge(context, Icons.cell_tower, entry.carrierName!),
                if (entry.countryCode != null && entry.countryCode!.isNotEmpty)
                  _badge(context, Icons.public, entry.countryCode!),
                if (sizeBytes != null)
                  _badge(
                    context,
                    fitsFreeSpace == false
                        ? Icons.warning_amber_rounded
                        : Icons.memory_rounded,
                    '预估 ${SizeFormatter.format(sizeBytes)}'
                    '${fitsFreeSpace == true ? ' · 可写入' : (fitsFreeSpace == false ? ' · 空间不足' : '')}',
                    color: fitsFreeSpace == false
                        ? theme.colorScheme.error
                        : (fitsFreeSpace == true ? Colors.green : null),
                  ),
                if (daysLeft != null)
                  _badge(
                    context,
                    Icons.event_outlined,
                    daysLeft < 0
                        ? '已超过激活期限 ${-daysLeft} 天'
                        : '剩余 $daysLeft 天激活 (${DateFormat('yyyy-MM-dd').format(entry.activateBy!)})',
                    color: daysLeft <= 14 ? theme.colorScheme.error : null,
                  ),
                if (entry.purchasePrice != null)
                  _badge(
                    context,
                    Icons.payments_outlined,
                    '${entry.currency} ${entry.purchasePrice!.toStringAsFixed(2)}',
                  ),
              ],
            ),
            if (entry.sourceNote != null && entry.sourceNote!.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                '渠道：${entry.sourceNote}',
                style: theme.textTheme.bodySmall,
              ),
            ],
            if (entry.notes != null && entry.notes!.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                entry.notes!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (entry.isDormant)
                  FilledButton.tonalIcon(
                    onPressed: () => _installEntry(entry),
                    icon: const Icon(Icons.sim_card_download_outlined, size: 18),
                    label: Text(
                      widget.onInstallLpa != null ? '一键写入读卡器' : '复制并安装',
                    ),
                  ),
                OutlinedButton.icon(
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: entry.lpaCode));
                    if (!mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('已复制 LPA 激活码')),
                    );
                  },
                  icon: const Icon(Icons.copy_rounded, size: 16),
                  label: const Text('复制 LPA'),
                ),
                OutlinedButton.icon(
                  onPressed: () => _openEditDialog(existing: entry),
                  icon: const Icon(Icons.edit_outlined, size: 16),
                  label: const Text('编辑'),
                ),
                TextButton(
                  onPressed: () async {
                    if (entry.id == null) return;
                    if (entry.isDormant) {
                      await _vault.markInstalled(entry.id!);
                    } else {
                      await _vault.markDormant(entry.id!);
                    }
                    await _reload();
                  },
                  child: Text(entry.isDormant ? '标记已写入' : '恢复待激活'),
                ),
                TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: theme.colorScheme.error,
                  ),
                  onPressed: () async {
                    if (entry.id == null) return;
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        title: const Text('删除未启用卡片？'),
                        content: Text('确定删除「${entry.nickname}」及其 LPA 激活码？删除后不可恢复。'),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.of(ctx).pop(false),
                            child: const Text('取消'),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.of(ctx).pop(true),
                            child: const Text('删除'),
                          ),
                        ],
                      ),
                    );
                    if (ok == true) {
                      await _vault.deleteEntry(entry.id!);
                      await _reload();
                    }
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

  Widget _badge(
    BuildContext context,
    IconData icon,
    String text, {
    Color? color,
  }) {
    final theme = Theme.of(context);
    final fg = color ?? theme.colorScheme.onSurfaceVariant;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: fg.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: fg),
          const SizedBox(width: 4),
          Text(text, style: theme.textTheme.labelSmall?.copyWith(color: fg)),
        ],
      ),
    );
  }
}
