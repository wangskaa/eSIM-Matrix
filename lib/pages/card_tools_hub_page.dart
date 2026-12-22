import 'package:flutter/material.dart';

import '../services/card_ledger_service.dart';
import '../services/card_vault_service.dart';
import 'card_ledger_page.dart';
import 'dormant_vault_page.dart';
import 'offline_toolbox_page.dart';

/// Unified hub connecting the Dormant eSIM Vault, Keep-Alive & Service Binding
/// Ledger, Offline Carrier/NVRAM Toolbox, and external-reader VoWiFi/PIN tools.
class CardToolsHubPage extends StatefulWidget {
  const CardToolsHubPage({
    super.key,
    this.connectedCards = const [],
    this.currentEid,
    this.freeNvramBytes,
    this.onInstallLpa,
    this.onOpenVoWifi,
    this.onManageSimPin,
  });

  final List<ConnectedCardRef> connectedCards;
  final String? currentEid;
  final int? freeNvramBytes;
  final Future<bool> Function(String lpaCode)? onInstallLpa;
  final VoidCallback? onOpenVoWifi;
  final VoidCallback? onManageSimPin;

  @override
  State<CardToolsHubPage> createState() => _CardToolsHubPageState();
}

class _CardToolsHubPageState extends State<CardToolsHubPage> {
  int _dormantCount = 0;
  int _urgentKeepAliveCount = 0;
  int _bindingCount = 0;

  @override
  void initState() {
    super.initState();
    _loadCounts();
  }

  Future<void> _loadCounts() async {
    try {
      final results = await Future.wait([
        CardVaultService().listEntries(status: DormantEsimEntry.statusDormant),
        CardLedgerService().listLedgers(),
        CardLedgerService().listAllBindings(),
      ]);
      final dormant = results[0] as List<DormantEsimEntry>;
      final ledgers = results[1] as List<ProfileLedgerEntry>;
      final bindings = results[2] as List<BoundServiceEntry>;
      final summary = CardLedgerService.summarize(ledgers, bindings);
      if (!mounted) return;
      setState(() {
        _dormantCount = dormant.length;
        _urgentKeepAliveCount =
            summary.expiredCount + summary.expiring7DaysCount;
        _bindingCount = summary.totalBindings;
      });
    } catch (_) {
      // Keep hub resilient even if DB has not initialized yet.
    }
  }

  Future<void> _pushAndRefresh(Widget page) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
    await _loadCounts();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('卡务与离线工具箱')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (widget.onOpenVoWifi != null || widget.onManageSimPin != null) ...[
            Text(
              '当前外接读卡器快捷操作',
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                if (widget.onOpenVoWifi != null)
                  FilledButton.icon(
                    onPressed: widget.onOpenVoWifi,
                    icon: const Icon(Icons.wifi_calling_3),
                    label: const Text('外接卡 VoWiFi (短信 / 语音)'),
                  ),
                if (widget.onManageSimPin != null)
                  OutlinedButton.icon(
                    onPressed: widget.onManageSimPin,
                    icon: const Icon(Icons.pin_outlined),
                    label: const Text('SIM PIN / PUK 管理'),
                  ),
              ],
            ),
            const SizedBox(height: 20),
          ],
          _hubCard(
            context,
            icon: Icons.inventory_2_outlined,
            color: Colors.teal,
            title: '未启用 eSIM / LPA 卡片库',
            subtitle: '囤卡管理、剪贴板自动识别 LPA 激活码、预估芯片空间并一键写入读卡器',
            badge: _dormantCount > 0 ? '待激活 $_dormantCount 张' : null,
            onTap: () => _pushAndRefresh(
              DormantVaultPage(
                onInstallLpa: widget.onInstallLpa,
                currentEid: widget.currentEid,
                freeNvramBytes: widget.freeNvramBytes,
              ),
            ),
          ),
          _hubCard(
            context,
            icon: Icons.account_balance_wallet_outlined,
            color: Colors.indigo,
            title: '保号账本、日历与费用汇总',
            subtitle: '记录每张海外卡余额、单次保号成本与周期，按紧迫度排期并一键标记已保号',
            badge: _urgentKeepAliveCount > 0
                ? '近期到期 $_urgentKeepAliveCount 张'
                : null,
            badgeError: _urgentKeepAliveCount > 0,
            onTap: () => _pushAndRefresh(
              CardLedgerPage(
                connectedCards: widget.connectedCards,
                initialTab: 0,
              ),
            ),
          ),
          _hubCard(
            context,
            icon: Icons.link_rounded,
            color: Colors.deepOrange,
            title: '服务绑定台账与删卡防护',
            subtitle: '记录 Telegram / Wise / OpenAI 等账号对应的卡与换绑历史，删除 eSIM 前自动警示',
            badge: _bindingCount > 0 ? '已登记 $_bindingCount 项' : null,
            onTap: () => _pushAndRefresh(
              CardLedgerPage(
                connectedCards: widget.connectedCards,
                initialTab: 2,
              ),
            ),
          ),
          _hubCard(
            context,
            icon: Icons.build_circle_outlined,
            color: Colors.blueGrey,
            title: '离线运营商 / APN / ePDG / 容量工具箱',
            subtitle: '离线查询各国 MCC-MNC / APN / VoWiFi ePDG 域名、运营商 Profile 占用容量库及 LPA 解析器',
            onTap: () => _pushAndRefresh(
              OfflineToolboxPage(
                currentEid: widget.currentEid,
                freeNvramBytes: widget.freeNvramBytes,
                onInstallLpa: widget.onInstallLpa,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _hubCard(
    BuildContext context, {
    required IconData icon,
    required Color color,
    required String title,
    required String subtitle,
    String? badge,
    bool badgeError = false,
    required VoidCallback onTap,
  }) {
    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Icon(icon, color: color, size: 26),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        if (badge != null)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color:
                                  (badgeError
                                          ? theme.colorScheme.error
                                          : color)
                                      .withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              badge,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: badgeError
                                    ? theme.colorScheme.error
                                    : color,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      subtitle,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Icon(Icons.chevron_right_rounded, color: theme.colorScheme.outline),
            ],
          ),
        ),
      ),
    );
  }
}
