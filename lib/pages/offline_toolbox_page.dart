import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/carrier_directory.dart';
import '../services/card_vault_service.dart';
import '../services/profile_size_prediction_service.dart';
import '../utils/size_formatter.dart';

/// Offline toolbox uniting:
/// 1. MCC-MNC / APN / 3GPP ePDG FQDN reference & calculator
/// 2. Bundled eSIM Profile NVRAM size catalog (`data/reference_sizes_simple.json`)
/// 3. Standalone clipboard/text LPA activation code parser
class OfflineToolboxPage extends StatefulWidget {
  const OfflineToolboxPage({
    super.key,
    this.currentEid,
    this.freeNvramBytes,
    this.onInstallLpa,
    this.initialTab = 0,
  });

  final String? currentEid;
  final int? freeNvramBytes;
  final Future<bool> Function(String lpaCode)? onInstallLpa;
  final int initialTab;

  @override
  State<OfflineToolboxPage> createState() => _OfflineToolboxPageState();
}

class _OfflineToolboxPageState extends State<OfflineToolboxPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(
    length: 3,
    vsync: this,
    initialIndex: widget.initialTab.clamp(0, 2),
  );
  final ProfileSizePredictionService _sizeService =
      ProfileSizePredictionService();
  final _carrierSearch = TextEditingController();
  final _mccInput = TextEditingController();
  final _mncInput = TextEditingController();
  final _sizeSearch = TextEditingController();
  final _freeKbInput = TextEditingController();
  final _lpaInput = TextEditingController();

  bool _loadingCatalog = true;

  @override
  void initState() {
    super.initState();
    if (widget.freeNvramBytes != null) {
      _freeKbInput.text = (widget.freeNvramBytes! / 1024).floor().toString();
    }
    _loadCatalog();
  }

  Future<void> _loadCatalog() async {
    await _sizeService.ensureLoaded();
    if (mounted) setState(() => _loadingCatalog = false);
  }

  @override
  void dispose() {
    _tabs.dispose();
    _carrierSearch.dispose();
    _mccInput.dispose();
    _mncInput.dispose();
    _sizeSearch.dispose();
    _freeKbInput.dispose();
    _lpaInput.dispose();
    super.dispose();
  }

  Future<void> _copy(String value, String label) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('已复制 $label：$value')));
  }

  int? get _effectiveFreeBytes {
    final kb = int.tryParse(_freeKbInput.text.trim());
    if (kb != null && kb > 0) return kb * 1024;
    return widget.freeNvramBytes;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('离线运营商与容量工具箱'),
        bottom: TabBar(
          controller: _tabs,
          tabs: const [
            Tab(icon: Icon(Icons.cell_tower_rounded), text: 'MCC/APN/ePDG'),
            Tab(icon: Icon(Icons.memory_rounded), text: 'eSIM 容量库'),
            Tab(icon: Icon(Icons.qr_code_2_rounded), text: 'LPA 解析'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabs,
        children: [_buildCarrierTab(), _buildSizeCatalogTab(), _buildLpaTab()],
      ),
    );
  }

  Widget _buildCarrierTab() {
    final theme = Theme.of(context);
    final results = CarrierDirectory.search(_carrierSearch.text);
    final customEpdg = CarrierDirectory.buildEpdgFqdn(
      _mccInput.text,
      _mncInput.text,
    );

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '3GPP 标准 ePDG 域名速算',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _mccInput,
                        keyboardType: TextInputType.number,
                        maxLength: 3,
                        decoration: const InputDecoration(
                          labelText: 'MCC (3位)',
                          hintText: '如 234',
                          counterText: '',
                          isDense: true,
                          border: OutlineInputBorder(),
                        ),
                        onChanged: (_) => setState(() {}),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: _mncInput,
                        keyboardType: TextInputType.number,
                        maxLength: 3,
                        decoration: const InputDecoration(
                          labelText: 'MNC (2-3位)',
                          hintText: '如 15',
                          counterText: '',
                          isDense: true,
                          border: OutlineInputBorder(),
                        ),
                        onChanged: (_) => setState(() {}),
                      ),
                    ),
                  ],
                ),
                if (customEpdg != null) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: SelectableText(
                          customEpdg,
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontFamily: 'monospace',
                            color: theme.colorScheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '复制 ePDG',
                        icon: const Icon(Icons.copy_rounded, size: 18),
                        onPressed: () => _copy(customEpdg, 'ePDG'),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _carrierSearch,
          decoration: InputDecoration(
            prefixIcon: const Icon(Icons.search),
            hintText: '搜索运营商/品牌/MCC-MNC/APN（如 VOXI、23415、3HK、Ultra）…',
            isDense: true,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
          ),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 10),
        for (final c in results)
          Card(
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
                          '${c.carrierName} (${c.countryCode})',
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.primaryContainer,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          'PLMN ${c.mcc}/${c.mnc}',
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontFamily: 'monospace',
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (c.brands.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      '常见品牌：${c.brands.join(' / ')}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      ActionChip(
                        avatar: const Icon(Icons.copy_rounded, size: 14),
                        label: Text('APN: ${c.apn}'),
                        onPressed: () => _copy(c.apn, 'APN'),
                      ),
                      ActionChip(
                        avatar: const Icon(Icons.dns_outlined, size: 14),
                        label: Text(c.epdgFqdn),
                        onPressed: () => _copy(c.epdgFqdn, 'ePDG'),
                      ),
                    ],
                  ),
                  if (c.vowifiNotes != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      'VoWiFi：${c.vowifiNotes}',
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  if (c.keepaliveHint != null) ...[
                    const SizedBox(height: 4),
                    Text(
                      '保号参考：${c.keepaliveHint}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildSizeCatalogTab() {
    final theme = Theme.of(context);
    if (_loadingCatalog) {
      return const Center(child: CircularProgressIndicator());
    }
    final freeBytes = _effectiveFreeBytes;
    final rows = _sizeService.searchReferenceSizes(
      _sizeSearch.text,
      eid: widget.currentEid,
      limit: 100,
    );

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '本地离线收录 ${_sizeService.referenceEntryCount} 条运营商 Profile 占用样本'
                '${widget.currentEid != null ? '（已按当前芯片 EUM 前缀匹配）' : ''}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: TextField(
                      controller: _sizeSearch,
                      decoration: InputDecoration(
                        prefixIcon: const Icon(Icons.search),
                        hintText: '搜索运营商、SM-DP+ 或 PLMN…',
                        isDense: true,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      onChanged: (_) => setState(() {}),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 2,
                    child: TextField(
                      controller: _freeKbInput,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(
                        labelText: '剩余空间 (KB)',
                        isDense: true,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      onChanged: (_) => setState(() {}),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        Expanded(
          child: rows.isEmpty
              ? const Center(child: Text('未找到匹配的容量样本'))
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                  itemCount: rows.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (_, idx) {
                    final r = rows[idx];
                    final spn = (r['serviceProviderName'] as String?) ?? '';
                    final rsp = (r['rsp'] as String?) ?? '';
                    final plmn = (r['plmn'] as String?) ?? '';
                    final size = r['matchedSize'] as int?;
                    final exact = r['exactEumMatch'] == true;
                    final fits =
                        freeBytes != null && size != null
                            ? size <= freeBytes
                            : null;
                    return ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        spn.isNotEmpty ? spn : rsp,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        'SM-DP+: $rsp${plmn.isNotEmpty ? '  ·  PLMN $plmn' : ''}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                        ),
                      ),
                      trailing: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          Text(
                            size != null
                                ? SizeFormatter.format(size)
                                : '未知',
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              color: fits == false
                                  ? theme.colorScheme.error
                                  : (fits == true ? Colors.green : null),
                            ),
                          ),
                          Text(
                            fits == false
                                ? '空间不足'
                                : (exact ? '精确芯片匹配' : '参考估算'),
                            style: theme.textTheme.labelSmall,
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildLpaTab() {
    final theme = Theme.of(context);
    final parsedList = LpaClipboardParser.parseAll(_lpaInput.text);

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        TextField(
          controller: _lpaInput,
          maxLines: 5,
          decoration: InputDecoration(
            labelText: '粘贴 LPA 激活码或整段运营商邮件/短信',
            hintText: 'LPA:1\$smdp.example.com\$MATCHING_ID...',
            border: const OutlineInputBorder(),
            suffixIcon: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: '从剪贴板粘贴',
                  icon: const Icon(Icons.content_paste_rounded),
                  onPressed: () async {
                    final clip = await Clipboard.getData(Clipboard.kTextPlain);
                    if (clip?.text != null && mounted) {
                      setState(() => _lpaInput.text = clip!.text!);
                    }
                  },
                ),
                if (_lpaInput.text.isNotEmpty)
                  IconButton(
                    tooltip: '清空',
                    icon: const Icon(Icons.clear),
                    onPressed: () => setState(() => _lpaInput.clear()),
                  ),
              ],
            ),
          ),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 12),
        if (_lpaInput.text.trim().isNotEmpty && parsedList.isEmpty)
          Card(
            color: theme.colorScheme.errorContainer.withValues(alpha: 0.4),
            child: const Padding(
              padding: EdgeInsets.all(12),
              child: Text('未识别到合法的 GSMA LPA:1\$ 激活码或 SM-DP+/Matching ID。'),
            ),
          ),
        for (final item in parsedList) ...[
          Builder(
            builder: (context) {
              final carrier = _sizeService.inferCarrierForSmdp(
                item.smdpAddress,
              );
              final size = _sizeService.predictSize(
                eid: widget.currentEid,
                smdpAddress: item.smdpAddress,
                serviceProviderName: carrier,
              );
              return Card(
                margin: const EdgeInsets.only(bottom: 12),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        carrier ?? item.smdpAddress,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 6),
                      SelectableText(
                        '标准 LPA: ${item.canonical}\n'
                        'SM-DP+: ${item.smdpAddress}\n'
                        'Matching ID: ${item.matchingId.isEmpty ? "(空)" : item.matchingId}'
                        '${item.smdpOid != null ? '\nSM-DP+ OID: ${item.smdpOid}' : ''}'
                        '\nConfirmation Code: ${item.confirmationCodeRequired ? "需要${item.confirmationCodeHint != null ? " (${item.confirmationCodeHint})" : ""}" : "不需要"}'
                        '${size != null ? '\n预估 NVRAM 占用: ${SizeFormatter.format(size)}' : ''}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                          height: 1.45,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          FilledButton.tonalIcon(
                            onPressed: () async {
                              final messenger = ScaffoldMessenger.of(context);
                              final now = DateTime.now().millisecondsSinceEpoch;
                              final existing = await CardVaultService()
                                  .findByLpa(item.canonical);
                              if (existing != null) {
                                if (!mounted) return;
                                messenger.showSnackBar(
                                  const SnackBar(
                                    content: Text('该 LPA 已在未启用卡片库中'),
                                  ),
                                );
                                return;
                              }
                              await CardVaultService().addEntry(
                                DormantEsimEntry(
                                  nickname: carrier ?? item.smdpAddress,
                                  lpaCode: item.canonical,
                                  smdpAddress: item.smdpAddress,
                                  matchingId: item.matchingId,
                                  smdpOid: item.smdpOid,
                                  confirmationCode: item.confirmationCodeHint,
                                  carrierName: carrier,
                                  predictedSizeBytes: size,
                                  createdAtMs: now,
                                  updatedAtMs: now,
                                ),
                              );
                              if (!mounted) return;
                              messenger.showSnackBar(
                                const SnackBar(
                                  content: Text('已存入「未启用 eSIM / LPA 卡片库」'),
                                ),
                              );
                            },
                            icon: const Icon(Icons.inventory_2_outlined, size: 18),
                            label: const Text('存入待激活库'),
                          ),
                          if (widget.onInstallLpa != null)
                            FilledButton.icon(
                              onPressed: () =>
                                  widget.onInstallLpa!(item.canonical),
                              icon: const Icon(
                                Icons.sim_card_download_outlined,
                                size: 18,
                              ),
                              label: const Text('写入当前读卡器'),
                            ),
                          OutlinedButton.icon(
                            onPressed: () => _copy(item.canonical, 'LPA'),
                            icon: const Icon(Icons.copy_rounded, size: 16),
                            label: const Text('复制标准 LPA'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ],
      ],
    );
  }
}
