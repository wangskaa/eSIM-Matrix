import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/app_localizations.dart';
import '../services/sms_relay_service.dart';
import '../services/remote_gateway_service.dart';
import '../settings/app_settings.dart';
import 'location_console_page.dart';
import 'proxy_console_page.dart';
import '../widgets/glass/glass_surface.dart';
import '../widgets/styled_header_scaffold.dart';
class SmsRelayPage extends StatefulWidget {
  const SmsRelayPage({super.key});

  @override
  State<SmsRelayPage> createState() => _SmsRelayPageState();
}

class _SmsRelayPageState extends State<SmsRelayPage>
    with WidgetsBindingObserver {
  final SmsRelayService _service = const SmsRelayService();
  final TextEditingController _endpointController = TextEditingController();
  final TextEditingController _tokenController = TextEditingController();
  final TextEditingController _chatIdController = TextEditingController();
  final TextEditingController _cfChannelController = TextEditingController();
  final TextEditingController _activationCodeController = TextEditingController();
  final TextEditingController _confirmationCodeController = TextEditingController();

  bool _loading = true;
  bool _saving = false;
  bool _requestingPermission = false;
  bool _available = false;
  bool _permissionGranted = false;
  bool _enabled = false;
  bool _tokenConfigured = false;
  String _mode = SmsRelayMode.telegram;
  bool _webhookTokenConfigured = false;
  bool _telegramTokenConfigured = false;
  bool _cfTokenConfigured = false;
  bool _testingCfWorker = false;
  bool _discoveringChat = false;
  bool _testingTelegram = false;
  int? _lastDeliveryAtMillis;
  String? _lastDeliveryError;
  String? _savedChatId;
  String? _savedWebhookEndpoint;
  String? _savedCfEndpoint;
  String? _savedCfChannelId;
  String? _lastSavedCfKey;
  String? _error;
  List<SmsHistoryEntry> _history = const <SmsHistoryEntry>[];
  List<Map<String, Object?>> _gatewayProfiles = const <Map<String, Object?>>[];
  String? _gatewayDefaultProfile;
  String? _gatewayApiToken;
  bool _loadingGatewayProfiles = false;
  bool _pendingGatewayProfileRefresh = false;
  bool _downloadingProfile = false;
  bool _runningCardOp = false;
  String? _remoteOpStatus;

  // Switch automation: roaming data guard + proxy linkage. These are stored in
  // AppSettings and applied by RemoteGatewayService on every profile switch.
  // The controller URL, secret and group live in the proxy console, which is the
  // only place that edits them, so this page does not carry copies.
  bool _guardEnabled = true;
  bool _guardRestoreOnRevert = true;
  bool _linkageBusy = false;
  String? _linkageStatus;
  bool _linkageStatusIsError = false;

  // Secondary sections start folded; the page's main job is the forwarding form.
  bool _historyExpanded = false;
  bool _remoteOpsExpanded = false;
  bool _linkageExpanded = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    RemoteGatewayService.instance.cardStateChange.addListener(
      _onRemoteCardChanged,
    );
    _endpointController.addListener(_onFormTextChanged);
    _cfChannelController.addListener(_onFormTextChanged);
    _tokenController.addListener(_onFormTextChanged);
    _chatIdController.addListener(_onFormTextChanged);
    _hydrateLinkage();
    unawaited(_load());
  }

  void _onFormTextChanged() {
    if (mounted) setState(() {});
  }

  void _onRemoteCardChanged() {
    if (!mounted || _saving || _runningCardOp || _downloadingProfile) return;
    if (!_available || _loading) {
      _pendingGatewayProfileRefresh = true;
      return;
    }
    unawaited(_refreshRemoteCardState());
  }

  Future<void> _refreshRemoteCardState() async {
    await _loadGatewayProfiles();
    if (!mounted) return;
    await _refreshStatusOnly();
  }

  void _hydrateLinkage() {
    final settings = AppSettings();
    _guardEnabled = settings.dataGuardEnabled;
    _guardRestoreOnRevert = settings.dataGuardRestoreOnRevert;
  }

  /// The gateway reads these switches on every switch, so they are written the
  /// moment they change. There is no Save button: a settings card whose only
  /// action is "save what you just toggled" is one more step to forget.
  Future<void> _persistLinkage() async {
    final settings = AppSettings();
    setState(() {
      _linkageBusy = true;
      _linkageStatus = null;
    });
    try {
      await settings.setDataGuardEnabled(_guardEnabled);
      await settings.setDataGuardRestoreOnRevert(_guardRestoreOnRevert);
      if (!mounted) return;
      setState(() {
        _linkageStatus = '已保存';
        _linkageStatusIsError = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _linkageStatus = '保存失败：$error';
        _linkageStatusIsError = true;
      });
    } finally {
      if (mounted) setState(() => _linkageBusy = false);
    }
  }

  void _toggleLinkage(VoidCallback change) {
    setState(change);
    unawaited(_persistLinkage());
  }

  /// The console owns injection testing now: it can pick a coordinate, show the
  /// providers that actually registered and report a real failure, none of which
  /// fits in a settings card.
  Future<void> _openLocationConsole() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const LocationConsolePage()),
    );
    if (!mounted) return;
    _hydrateLinkage();
    setState(() {});
  }

  Future<void> _openProxyConsole() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const ProxyConsolePage()),
    );
    if (!mounted) return;
    _hydrateLinkage();
    setState(() {});
  }

  @override
  void dispose() {
    RemoteGatewayService.instance.cardStateChange.removeListener(
      _onRemoteCardChanged,
    );
    WidgetsBinding.instance.removeObserver(this);
    _endpointController.removeListener(_onFormTextChanged);
    _cfChannelController.removeListener(_onFormTextChanged);
    _tokenController.removeListener(_onFormTextChanged);
    _chatIdController.removeListener(_onFormTextChanged);
    _lastSavedCfKey = null;
    _endpointController.dispose();
    _tokenController.dispose();
    _cfChannelController.dispose();
    _chatIdController.dispose();
    _activationCodeController.dispose();
    _confirmationCodeController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _available &&
        !_requestingPermission &&
        !_saving) {
      unawaited(_refreshStatusOnly());
    }
  }

  Future<void> _refreshStatusOnly() async {
    try {
      final permissionGranted = await _service.hasPermission();
      final configuration = await _service.loadConfiguration();
      final history = await _service.loadHistory();
      if (!mounted) return;
      setState(() {
        _permissionGranted = permissionGranted;
        _lastDeliveryAtMillis = configuration.lastDeliveryAtMillis;
        _lastDeliveryError = configuration.lastDeliveryError;
        _history = history;
        if (permissionGranted && _error == 'permission_denied') {
          _error = null;
        }
      });
    } catch (_) {}
  }
  Future<void> _load() async {
    if (mounted) setState(() => _loading = true);
    try {
      final available = await _service.isAvailable();
      if (!mounted) return;
      if (!available) {
        setState(() {
          _available = false;
          _loading = false;
        });
        return;
      }
      final permissionGranted = await _service.hasPermission();
      final configuration = await _service.loadConfiguration();
      final history = await _service.loadHistory();
      RemoteGatewayConfiguration? gwConfig;
      try {
        gwConfig = await _service.loadGatewayConfiguration();
      } catch (_) {}
      if (!mounted) return;
      _savedWebhookEndpoint = configuration.webhookEndpoint;
      _savedCfEndpoint = configuration.cfEndpoint;
      _savedCfChannelId = configuration.cfChannelId;
      _endpointController.text = switch (configuration.mode) {
        SmsRelayMode.cfWorker =>
          configuration.cfEndpoint ?? configuration.endpoint ?? '',
        SmsRelayMode.webhook =>
          configuration.webhookEndpoint ?? configuration.endpoint ?? '',
        _ => configuration.webhookEndpoint ?? configuration.endpoint ?? '',
      };
      _chatIdController.text = configuration.telegramChatId ?? '';
      _cfChannelController.text = configuration.cfChannelId ?? '';
      _cfTokenConfigured = configuration.cfTokenConfigured;
      _savedChatId = configuration.telegramChatId;
      setState(() {
        _available = true;
        _permissionGranted = permissionGranted;
        _enabled = configuration.enabled;
        _mode = configuration.mode;
        _tokenConfigured = switch (configuration.mode) {
          SmsRelayMode.telegram => configuration.telegramTokenConfigured,
          SmsRelayMode.cfWorker => configuration.cfTokenConfigured,
          _ => configuration.webhookTokenConfigured,
        };
        _webhookTokenConfigured = configuration.webhookTokenConfigured;
        _telegramTokenConfigured = configuration.telegramTokenConfigured;
        _lastDeliveryAtMillis = configuration.lastDeliveryAtMillis;
        _lastDeliveryError = configuration.lastDeliveryError;
        _history = history;
        _gatewayApiToken = gwConfig?.apiToken;
        _error = null;
        _loading = false;
      });
      if (_enabled) {
        unawaited(RemoteGatewayService.instance.resumeIfEnabled());
      }
      unawaited(_loadGatewayProfiles());
    } on PlatformException {
      if (!mounted) return;
      setState(() {
        _error = 'settings_unavailable';
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _error = 'settings_unavailable';
        _loading = false;
      });
    }
  }

  Future<bool> _requestPermission() async {
    setState(() => _requestingPermission = true);
    try {
      final granted = await _service.requestPermission();
      if (!mounted) return granted;
      setState(() {
        _permissionGranted = granted;
        _error = granted ? null : 'permission_denied';
        _requestingPermission = false;
      });
      return granted;
    } on PlatformException {
      if (!mounted) return false;
      setState(() {
        _error = 'settings_unavailable';
        _requestingPermission = false;
      });
      return false;
    }
  }

  void _onEnabledChanged(bool enabled) {
    setState(() {
      _enabled = enabled;
      _error = null;
    });
    unawaited(_persistEnabledToggle(enabled));
    if (enabled && !_permissionGranted && !_requestingPermission) {
      unawaited(_requestPermission());
    }
  }

  Future<void> _persistEnabledToggle(bool enabled) async {
    final isTelegram = _mode == SmsRelayMode.telegram;
    final isCf = _mode == SmsRelayMode.cfWorker;
    final endpoint = _endpointController.text.trim();
    final telegramChatId = _chatIdController.text.trim();
    final cfChannelId = _cfChannelController.text.trim();
    if (enabled) {
      final incomplete =
          (isTelegram && telegramChatId.isEmpty) ||
          (isCf && (cfChannelId.isEmpty || !SmsRelayService.isSecureEndpoint(endpoint))) ||
          (!isTelegram && !isCf && !SmsRelayService.isSecureEndpoint(endpoint));
      if (incomplete) {
        if (mounted) {
          setState(() => _enabled = false);
        }
        return;
      }
    }
    try {
      await _service.saveConfiguration(
        mode: _mode,
        endpoint: isTelegram ? null : (endpoint.isEmpty ? null : endpoint),
        telegramChatId: isTelegram ? (telegramChatId.isEmpty ? null : telegramChatId) : null,
        cfChannelId: isCf ? (cfChannelId.isEmpty ? null : cfChannelId) : null,
        token: _tokenController.text,
        enabled: enabled,
      );
      if (enabled) {
        unawaited(RemoteGatewayService.instance.resumeIfEnabled());
      } else {
        unawaited(RemoteGatewayService.instance.stop());
      }
    } catch (_) {
      if (mounted) {
        setState(() => _enabled = !enabled);
      }
    }
  }
  void _onModeChanged(String? mode) {
    if (mode == null || mode == _mode) return;
    final currentEndpoint = _endpointController.text.trim();
    if (_mode == SmsRelayMode.cfWorker && currentEndpoint.isNotEmpty) {
      _savedCfEndpoint = currentEndpoint;
    } else if (_mode == SmsRelayMode.webhook && currentEndpoint.isNotEmpty) {
      _savedWebhookEndpoint = currentEndpoint;
    }
    _tokenController.clear();
    setState(() {
      _mode = mode;
      _tokenConfigured = switch (mode) {
        SmsRelayMode.telegram => _telegramTokenConfigured,
        SmsRelayMode.cfWorker => _cfTokenConfigured,
        _ => _webhookTokenConfigured,
      };
      if (mode == SmsRelayMode.cfWorker) {
        final nextCf = _savedCfEndpoint?.trim() ?? '';
        _endpointController.text =
            nextCf.isNotEmpty ? nextCf : 'https://sms-kv.758777.xyz';
        if (_cfChannelController.text.trim().isEmpty) {
          _generateRandomChannel();
        }
      } else if (mode == SmsRelayMode.webhook) {
        _endpointController.text = _savedWebhookEndpoint ?? '';
      }
      _error = null;
    });
  }

  Future<void> _discoverTelegramChat() async {
    final l10n = AppLocalizations.of(context)!;
    if (_tokenController.text.trim().isEmpty && !_telegramTokenConfigured) {
      setState(() => _error = 'token_required');
      return;
    }
    setState(() {
      _discoveringChat = true;
      _error = null;
    });
    try {
      final chat = await _service.discoverTelegramChat(
        token: _tokenController.text.trim(),
      );
      if (!mounted) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(l10n.smsRelayConfirmPrivateChat),
          content: Text(
            l10n.smsRelayDiscoveredPrivateChat(chat.displayName, chat.chatId),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(l10n.smsRelayUsePrivateChat),
            ),
          ],
        ),
      );
      if (confirmed == true && mounted) {
        _chatIdController.text = chat.chatId;
        setState(() => _error = null);
      }
    } on PlatformException catch (error) {
      if (mounted) setState(() => _error = _platformError(error.code));
    } catch (_) {
      if (mounted) setState(() => _error = 'telegram_request_failed');
    } finally {
      if (mounted) setState(() => _discoveringChat = false);
    }
  }

  Future<void> _testTelegram() async {
    final l10n = AppLocalizations.of(context)!;
    setState(() {
      _testingTelegram = true;
      _error = null;
    });
    try {
      await _service.testTelegram();
      final history = await _service.loadHistory();
      if (mounted) {
        setState(() => _history = history);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(l10n.smsRelayTelegramTestSent)));
      }
    } on PlatformException catch (error) {
      if (mounted) setState(() => _error = _platformError(error.code));
    } catch (_) {
      if (mounted) setState(() => _error = 'telegram_request_failed');
    } finally {
      if (mounted) setState(() => _testingTelegram = false);
    }
  }

  void _generateRandomChannel() {
    final random = Random.secure();
    final hex = List.generate(8, (_) => random.nextInt(16).toRadixString(16)).join();
    setState(() {
      _cfChannelController.text = 'ch_$hex';
    });
  }

  void _generateRandomSecret() {
    final random = Random.secure();
    final hex = List.generate(64, (_) => random.nextInt(16).toRadixString(16)).join();
    setState(() {
      _tokenController.text = hex;
    });
  }

  Widget _buildDualDeliveryBanner() {
    final activeChannels = <String>[
      if (_telegramTokenConfigured && (_savedChatId?.isNotEmpty ?? false))
        'Telegram Bot',
      if (_cfTokenConfigured &&
          (_savedCfEndpoint?.isNotEmpty ?? false) &&
          (_savedCfChannelId?.isNotEmpty ?? false))
        'Cloudflare 加密隧道',
      if (_webhookTokenConfigured && (_savedWebhookEndpoint?.isNotEmpty ?? false))
        'Webhook',
    ];
    final isMulti = activeChannels.length >= 2;
    final colorScheme = Theme.of(context).colorScheme;
    final bgColor = isMulti
        ? Colors.green.withValues(alpha: 0.12)
        : colorScheme.surfaceContainerHighest.withValues(alpha: 0.4);
    final borderColor = isMulti
        ? Colors.green.withValues(alpha: 0.35)
        : colorScheme.outlineVariant.withValues(alpha: 0.5);
    final iconColor = isMulti ? Colors.green.shade700 : colorScheme.onSurfaceVariant;
    final text = isMulti
        ? '已启用多通道同时双发：${activeChannels.join(' + ')}（收到短信与来电将并行送达，互不阻塞）'
        : '支持同时双发：分别保存「Telegram Bot」与「Cloudflare 加密隧道」后，收到短信与来电将自动双发至两个通道。';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: borderColor),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            isMulti ? Icons.hub_rounded : Icons.info_outline_rounded,
            size: 18,
            color: iconColor,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 12,
                height: 1.4,
                color: isMulti ? colorScheme.onSurface : colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _getLiveWebUrl({bool masked = false}) {
    final endpoint = _endpointController.text.trim().replaceAll(RegExp(r'/+$'), '');
    final channel = _cfChannelController.text.trim();
    final typedKey = _tokenController.text.trim();
    final key = typedKey.isNotEmpty ? typedKey : (_lastSavedCfKey ?? '');
    final base = endpoint.isNotEmpty ? endpoint : 'https://sms-kv.758777.xyz';
    if (key.isNotEmpty) {
      if (masked) {
        final preview = key.length > 8
            ? '${key.substring(0, 4)}••••${key.substring(key.length - 4)}'
            : '••••';
        return '$base/?channel=$channel#key=$preview';
      }
      return '$base/?channel=$channel#key=$key';
    }
    return '$base/?channel=$channel';
  }

  Future<void> _testCfWorker() async {
    setState(() {
      _testingCfWorker = true;
      _error = null;
    });
    try {
      await _service.testCfWorker();
      final history = await _service.loadHistory();
      if (mounted) {
        setState(() => _history = history);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('CF Worker 加密隧道测试消息已送达！')),
        );
      }
    } on PlatformException catch (error) {
      if (mounted) setState(() => _error = _platformError(error.code));
    } catch (_) {
      if (mounted) setState(() => _error = 'network_error');
    } finally {
      if (mounted) setState(() => _testingCfWorker = false);
    }
  }

  String _platformError(String code) => switch (code) {
    'invalid_endpoint' || 'https_required' => 'invalid_endpoint',
    'token_required' || 'telegram_config_required' || 'cf_config_required' => 'token_required',
    'invalid_chat_id' => 'invalid_chat_id',
    'invalid_channel_id' => 'invalid_channel_id',
    'invalid_cf_secret' => 'invalid_cf_secret',
    'permission_required' => 'permission_required',
    'invalid_bot_token' ||
    'telegram_api_error' ||
    'telegram_api_rejected' ||
    'telegram_invalid_response' ||
    'telegram_network_error' ||
    'telegram_response_too_large' ||
    'telegram_transport_error' ||
    'telegram_unavailable' => 'telegram_request_failed',
    _ => 'settings_unavailable',
  };

  Future<void> _save() async {
    final l10n = AppLocalizations.of(context)!;
    final isTelegram = _mode == SmsRelayMode.telegram;
    final isCf = _mode == SmsRelayMode.cfWorker;
    final endpoint = _endpointController.text.trim();
    final telegramChatId = _chatIdController.text.trim();
    final cfChannelId = _cfChannelController.text.trim();
    if (!isTelegram && !SmsRelayService.isSecureEndpoint(endpoint)) {
      setState(() => _error = 'invalid_endpoint');
      return;
    }
    if (isTelegram && telegramChatId.isEmpty) {
      setState(() => _error = 'invalid_chat_id');
      return;
    }
    if (isCf && cfChannelId.isEmpty) {
      setState(() => _error = 'invalid_channel_id');
      return;
    }
    if (isTelegram && telegramChatId != _savedChatId) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(l10n.smsRelayConfirmPrivateChat),
          content: Text('${l10n.smsRelayPrivacy}\n\nChat ID: $telegramChatId'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: Text(l10n.cancel)),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(l10n.save)),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    if (_enabled && !_permissionGranted) {
      if (!await _requestPermission() || !mounted) return;
    }

    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final savedToken = _tokenController.text.trim();
      await _service.saveConfiguration(
        mode: _mode,
        endpoint: isTelegram ? null : endpoint,
        telegramChatId: isTelegram ? telegramChatId : null,
        cfChannelId: isCf ? cfChannelId : null,
        token: _tokenController.text,
        enabled: _enabled,
      );
      if (!mounted) return;
      if (isCf && savedToken.isNotEmpty) {
        _lastSavedCfKey = savedToken;
      }
      _tokenController.clear();
      await _load();
      if (_enabled) {
        unawaited(RemoteGatewayService.instance.resumeIfEnabled());
      } else {
        unawaited(RemoteGatewayService.instance.stop());
      }
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(l10n.smsRelaySaved)));
      }
    } on PlatformException catch (error) {
      if (!mounted) return;
      setState(() => _error = _platformError(error.code));
    } catch (_) {
      if (mounted) setState(() => _error = 'settings_unavailable');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _clearToken() async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.smsRelayClearToken),
        content: Text(l10n.smsRelayClearTokenConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.smsRelayForgetToken),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    try {
      await _service.clearToken();
      if (!mounted) return;
      _lastSavedCfKey = null;
      _tokenController.clear();
      await _load();
      unawaited(RemoteGatewayService.instance.stop());
    } on PlatformException {
      if (mounted) setState(() => _error = 'settings_unavailable');
    }
  }

  String _errorMessage(AppLocalizations l10n) => switch (_error) {
    'invalid_endpoint' => l10n.smsRelayInvalidEndpoint,
    'token_required' =>
      _mode == SmsRelayMode.telegram
          ? l10n.smsRelayBotTokenRequired
          : _mode == SmsRelayMode.cfWorker
              ? '请输入或生成 256 位隧道加密密钥'
              : l10n.smsRelayTokenRequired,
    'invalid_channel_id' => '请输入有效的通道 ID（4~64位字母数字或下划线）',
    'invalid_cf_secret' => '隧道密钥格式无效，请提供 64 位 Hex 或 32 字节 Base64 密钥',
    'invalid_chat_id' => l10n.smsRelayInvalidPrivateChat,
    'private_chat_not_found' => l10n.smsRelayPrivateChatNotFound,
    'telegram_request_failed' => l10n.smsRelayTelegramRequestFailed,
    'permission_required' ||
    'permission_denied' => l10n.smsRelayPermissionDenied,
    _ => l10n.smsRelaySettingsFailed,
  };

  String _deliveryLabel(AppLocalizations l10n) {
    if (_lastDeliveryError != null) {
      return l10n.smsRelayDeliveryFailed(_lastDeliveryError!);
    }
    final deliveredAt = _lastDeliveryAtMillis;
    if (deliveredAt == null) return l10n.smsRelayNoDelivery;
    final time = DateTime.fromMillisecondsSinceEpoch(
      deliveredAt,
    ).toLocal().toString();
    return l10n.smsRelayLastDelivery(time);
  }

  void _openSettings() {
    unawaited(openAppSettings());
  }

  Widget _buildCardContainer({
    required Widget child,
    Color? color,
    EdgeInsetsGeometry? padding = const EdgeInsets.all(16),
    EdgeInsetsGeometry? margin,
  }) {
    final glass = AppSettings().enableGlassUi;
    if (glass) {
      return Padding(
        padding: margin ?? EdgeInsets.zero,
        child: GlassSurface(
          radius: 20,
          child: Container(
            decoration: BoxDecoration(
              color: color ?? Colors.white.withValues(alpha: 0.05),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.18),
                width: 1,
              ),
            ),
            padding: padding,
            child: child,
          ),
        ),
      );
    }
    return Card(
      color: color,
      margin: margin,
      child: padding != null ? Padding(padding: padding, child: child) : child,
    );
  }

  /// Secondary sections are folded by default: the page's primary job is
  /// "forward SMS", and the card list had grown to five screens of controls the
  /// user only needs occasionally.
  Widget _buildCollapsibleCard({
    required String title,
    required IconData icon,
    required bool expanded,
    required VoidCallback onToggle,
    required List<Widget> children,
    String? subtitle,
    List<Widget> actions = const <Widget>[],
  }) {
    final theme = Theme.of(context);
    return _buildCardContainer(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            onTap: onToggle,
            borderRadius: BorderRadius.circular(20),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
              child: Row(
                children: [
                  Icon(icon, color: theme.colorScheme.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        if (subtitle != null)
                          Text(subtitle, style: theme.textTheme.bodySmall),
                      ],
                    ),
                  ),
                  ...actions,
                  Icon(
                    expanded ? Icons.expand_less : Icons.expand_more,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
          if (expanded)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: children,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildPermissionCard(AppLocalizations l10n) {
    return _buildCardContainer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.smsRelayPermissionRequired,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          Text(l10n.smsRelayPermissionHelp),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                onPressed: _requestingPermission ? null : _requestPermission,
                icon: const Icon(Icons.sms_outlined),
                label: Text(l10n.smsRelayGrantPermission),
              ),
              TextButton(
                onPressed: _openSettings,
                child: Text(l10n.openSettings),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildUnavailableCard(AppLocalizations l10n) {
    return _buildCardContainer(
      child: Text(l10n.smsRelayUnavailable),
    );
  }

  Future<void> _refreshHistory() async {
    try {
      final history = await _service.loadHistory();
      final configuration = await _service.loadConfiguration();
      if (!mounted) return;
      setState(() {
        _history = history;
        _lastDeliveryAtMillis = configuration.lastDeliveryAtMillis;
        _lastDeliveryError = configuration.lastDeliveryError;
      });
    } catch (_) {}
  }

  Future<void> _deleteHistoryItem(String id) async {
    try {
      await _service.deleteHistoryItem(id);
      await _refreshHistory();
    } catch (_) {}
  }

  Future<void> _retryFailedHistory({String? id}) async {
    try {
      final count = await _service.retryFailedHistory(id: id);
      await _refreshHistory();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              count > 0 ? '✅ 已成功补发 $count 条短信' : '⚠️ 补发未成功，请检查网络或 Bot 配置',
            ),
          ),
        );
      }
    } catch (_) {}
  }

  Future<void> _clearAllHistory() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清空短信转发记录'),
        content: const Text('确定要删除所有本地保存的历史短信转发记录吗？此操作不可恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认清空'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await _service.clearHistory();
      await _refreshHistory();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已清空所有历史短信记录')),
        );
      }
    } catch (_) {}
  }

  Future<void> _loadGatewayProfiles() async {
    if (_loadingGatewayProfiles) {
      _pendingGatewayProfileRefresh = true;
      return;
    }
    _pendingGatewayProfileRefresh = false;
    if (mounted) setState(() => _loadingGatewayProfiles = true);
    try {
      final st = await RemoteGatewayService.instance.status();
      final list = await RemoteGatewayService.instance.listProfiles();
      RemoteGatewayConfiguration? gwConfig;
      try {
        gwConfig = await _service.loadGatewayConfiguration();
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _gatewayProfiles = list;
        _gatewayDefaultProfile = st['defaultProfile'] as String?;
        if (gwConfig != null) {
          _gatewayApiToken = gwConfig.apiToken;
        }
      });
    } catch (_) {
    } finally {
      if (mounted) {
        setState(() => _loadingGatewayProfiles = false);
        if (_pendingGatewayProfileRefresh &&
            !_saving &&
            !_runningCardOp &&
            !_downloadingProfile) {
          _pendingGatewayProfileRefresh = false;
          unawaited(_loadGatewayProfiles());
        }
      }
    }
  }

  Future<void> _downloadProfileFromUi({String? overrideCode}) async {
    final code = (overrideCode ?? _activationCodeController.text).trim();
    final cc = _confirmationCodeController.text.trim();
    if (code.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先输入 LPA:1\$... 激活码')),
      );
      return;
    }
    setState(() {
      _downloadingProfile = true;
      _remoteOpStatus = '⏳ 正在连接 SM-DP+ 服务器下载并写入 eUICC 芯片（约需 15~45 秒）...';
    });
    try {
      final res = await RemoteGatewayService.instance.downloadProfile(
        code,
        confirmationCode: cc.isEmpty ? null : cc,
        onStatus: (msg) {
          if (mounted) setState(() => _remoteOpStatus = '⏳ $msg');
        },
      );
      if (!mounted) return;
      if (overrideCode == null) {
        _activationCodeController.clear();
        _confirmationCodeController.clear();
      }
      setState(() {
        _remoteOpStatus = '✅ 下卡成功！ICCID: ${res['iccid'] ?? ''}';
      });
      await _loadGatewayProfiles();
    } catch (e) {
      if (mounted) {
        setState(() => _remoteOpStatus = '❌ 下卡失败: $e');
      }
    } finally {
      if (mounted) setState(() => _downloadingProfile = false);
    }
  }

  Future<void> _switchProfileFromUi(String iccid, String alias) async {
    setState(() {
      _runningCardOp = true;
      _remoteOpStatus = '⚡ 正在切换至【$alias】...';
    });
    try {
      await RemoteGatewayService.instance.switchProfile(iccid);
      if (!mounted) return;
      setState(() {
        _remoteOpStatus = '🔄 已切换至【$alias】，正在等待基带漫游搜网驻留...';
      });
      await _loadGatewayProfiles();
    } catch (e) {
      if (mounted) {
        setState(() => _remoteOpStatus = '❌ 切卡失败: $e');
      }
    } finally {
      if (mounted) setState(() => _runningCardOp = false);
    }
  }

  Future<void> _setDefaultFromUi() async {
    setState(() => _runningCardOp = true);
    try {
      final res = await RemoteGatewayService.instance.setDefaultProfile();
      if (!mounted) return;
      setState(() {
        _gatewayDefaultProfile = res['defaultProfile'] as String?;
        _remoteOpStatus = '✅ 已将【${res['defaultProfile']}】设为默认回滚主卡';
      });
    } catch (e) {
      if (mounted) {
        setState(() => _remoteOpStatus = '❌ 设定默认主卡失败: $e');
      }
    } finally {
      if (mounted) setState(() => _runningCardOp = false);
    }
  }

  Future<void> _deleteProfileFromUi(String iccid, String alias) async {
    setState(() => _runningCardOp = true);
    try {
      final req = await RemoteGatewayService.instance.requestDeleteProfile(iccid);
      final token = '${req['token'] ?? ''}';
      if (!mounted) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('⚠️ 确认永久删除 eSIM 卡片'),
          content: Text(
            '即将从物理 eUICC 芯片中彻底抹除以下卡片：\n\n'
            '• 名称：$alias\n'
            '• ICCID：$iccid\n'
            '• 安全确认码：$token\n\n'
            '删除后不可撤销（系统将自动向运营商服务器发送删除通知以释放二维码）。确定继续吗？',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.error,
              ),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确认彻底删除'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      setState(() => _remoteOpStatus = '⏳ 正在从芯片抹除【$alias】并同步通知服务器...');
      await RemoteGatewayService.instance.confirmDeleteProfile(token);
      if (!mounted) return;
      setState(() => _remoteOpStatus = '🗑️ 已成功删除卡片【$alias】');
      await _loadGatewayProfiles();
    } catch (e) {
      if (mounted) {
        setState(() => _remoteOpStatus = '❌ 删卡失败: $e');
      }
    } finally {
      if (mounted) setState(() => _runningCardOp = false);
    }
  }

  String _formatHistoryTime(int millis) {
    if (millis <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(millis).toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}';
  }

  /// Settings for what the gateway does automatically on every profile switch:
  /// turn mobile data off for the roaming card, and move the proxy node to the
  /// card's country. Both are applied by RemoteGatewayService, so this card only
  /// writes AppSettings.
  Widget _buildLinkageCard() {
    final theme = Theme.of(context);
    final subtle = theme.colorScheme.onSurfaceVariant;
    return _buildCollapsibleCard(
      title: '切卡自动化',
      icon: Icons.bolt_outlined,
      expanded: _linkageExpanded,
      onToggle: () => setState(() => _linkageExpanded = !_linkageExpanded),
      subtitle: '开关即时生效，无需保存',
      actions: [
        if (_linkageStatus != null)
          Padding(
            padding: const EdgeInsets.only(right: 4),
            child: Text(
              _linkageStatus!,
              style: TextStyle(
                fontSize: 12,
                color: _linkageStatusIsError
                    ? theme.colorScheme.error
                    : theme.colorScheme.primary,
              ),
            ),
          ),
      ],
      children: [
        Text(
          '流量卫士只在这里；代理与定位的开关、节点和坐标都在各自的控制台里。',
          style: TextStyle(fontSize: 12, color: subtle),
        ),
        const Divider(height: 24),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('流量卫士：切卡时关闭移动数据'),
            subtitle: Text(
              '需要特权构建（MODIFY_PHONE_STATE）或 root；都没有时只提示、不强制',
              style: TextStyle(fontSize: 12, color: subtle),
            ),
            value: _guardEnabled,
            onChanged: _linkageBusy
                ? null
                : (value) => _toggleLinkage(() => _guardEnabled = value),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('切回默认卡时恢复数据开关'),
            subtitle: Text(
              '按切卡前记录的状态还原，不会把主卡数据永久关掉',
              style: TextStyle(fontSize: 12, color: subtle),
            ),
            value: _guardRestoreOnRevert,
            onChanged: _linkageBusy
                ? null
                : (value) => _toggleLinkage(() => _guardRestoreOnRevert = value),
          ),
          const Divider(height: 24),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: _openProxyConsole,
              icon: const Icon(Icons.wifi_tethering, size: 16),
              label: const Text('代理控制台（节点 / 策略组 / 联动开关）'),
            ),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: _openLocationConsole,
              icon: const Icon(Icons.my_location, size: 16),
              label: const Text('虚拟定位控制台（坐标 / 通道 / 联动开关）'),
            ),
          ),
      ],
    );
  }

  Widget _buildHistoryCard(AppLocalizations l10n) {
    final theme = Theme.of(context);
    return _buildCollapsibleCard(
      title: '历史短信转发记录 (${_history.length})',
      icon: Icons.history_edu_outlined,
      expanded: _historyExpanded,
      onToggle: () => setState(() => _historyExpanded = !_historyExpanded),
      subtitle: _deliveryLabel(l10n),
      actions: [
        IconButton(
          onPressed: _refreshHistory,
          tooltip: '刷新记录',
          icon: const Icon(Icons.refresh, size: 20),
        ),
        if (_history.isNotEmpty)
          IconButton(
            onPressed: _clearAllHistory,
            tooltip: '清空记录',
            icon: Icon(
              Icons.delete_sweep_outlined,
              size: 20,
              color: theme.colorScheme.error,
            ),
          ),
      ],
      children: [
        if (_history.isEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.4),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              '暂无短信转发记录。收到新短信或发送测试消息后，此处会显示完整内容、发件号码与接收卡槽。',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          )
        else
          ListView.separated(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                itemCount: _history.length,
                separatorBuilder: (_, _) => const SizedBox(height: 10),
                itemBuilder: (context, index) {
                  final item = _history[index];
                  final slotLabel = item.slotIndex != null ? 'SIM ${item.slotIndex! + 1}' : null;
                  final originParts = <String>[
                    ?slotLabel,
                    ?item.carrierName,
                  ];
                  final originText = originParts.isEmpty ? '本机接收' : originParts.join(' · ');
                  final statusText = item.delivered
                      ? '已转发 (${item.mode == SmsRelayMode.telegram ? "Telegram" : item.mode == SmsRelayMode.cfWorker ? "CF Worker" : "Webhook"})'
                      : '失败 (${item.errorCode ?? "error"})';
                  return Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: item.delivered
                            ? theme.colorScheme.outlineVariant.withValues(alpha: 0.5)
                            : theme.colorScheme.error.withValues(alpha: 0.6),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                '发件人: ${item.sender}',
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                              decoration: BoxDecoration(
                                color: item.delivered
                                    ? Colors.green.withValues(alpha: 0.18)
                                    : theme.colorScheme.errorContainer,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                statusText,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: item.delivered
                                      ? Colors.greenAccent.shade200
                                      : theme.colorScheme.onErrorContainer,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '$originText · ${_formatHistoryTime(item.receivedAtMillis)}',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.surface.withValues(alpha: 0.7),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: SelectableText(
                            item.body,
                            style: theme.textTheme.bodyMedium,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          alignment: WrapAlignment.end,
                          spacing: 4,
                          children: [
                            if (item.otp != null && item.otp!.isNotEmpty)
                              FilledButton.tonalIcon(
                                onPressed: () {
                                  Clipboard.setData(ClipboardData(text: item.otp!));
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(content: Text('已复制验证码: ${item.otp}')),
                                  );
                                },
                                icon: const Icon(Icons.key_outlined, size: 15),
                                label: Text('复制验证码 ${item.otp}'),
                              ),
                            if (!item.delivered)
                              TextButton.icon(
                                onPressed: () => _retryFailedHistory(id: item.id),
                                icon: const Icon(Icons.refresh, size: 16),
                                label: const Text('重发'),
                              ),
                            TextButton.icon(
                              onPressed: () {
                                Clipboard.setData(ClipboardData(text: item.body));
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('已复制短信内容')),
                                );
                              },
                              icon: const Icon(Icons.copy_outlined, size: 16),
                              label: const Text('复制全文'),
                            ),
                            TextButton.icon(
                              onPressed: () => _deleteHistoryItem(item.id),
                              icon: Icon(
                                Icons.delete_outline,
                                size: 16,
                                color: theme.colorScheme.error,
                              ),
                              label: Text(
                                '删除',
                                style: TextStyle(color: theme.colorScheme.error),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  );
                },
              ),
      ],
    );
  }

  Widget _buildRemoteOpsCard() {
    final theme = Theme.of(context);
    final gateway = RemoteGatewayService.instance;
    final apiUrl = gateway.apiUrl;
    return _buildCollapsibleCard(
      title: '远程下卡 / 切卡 / 删卡',
      icon: Icons.cloud_sync_outlined,
      expanded: _remoteOpsExpanded,
      onToggle: () => setState(() => _remoteOpsExpanded = !_remoteOpsExpanded),
      subtitle: gateway.isRunning
          ? '🟢 网关运行中 · ${apiUrl ?? "http://127.0.0.1:8787/"}'
          : '⚪ 网关待命（保存上方配置后自动启动）',
      actions: [
        IconButton(
          onPressed: _loadingGatewayProfiles ? null : _loadGatewayProfiles,
          tooltip: '刷新卡内列表与网关状态',
          icon: _loadingGatewayProfiles
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.refresh, size: 20),
        ),
      ],
      children: [
        if (apiUrl != null || (_gatewayApiToken?.isNotEmpty ?? false)) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (apiUrl != null)
                OutlinedButton.icon(
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: apiUrl));
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('已复制 Web 面板地址: $apiUrl')),
                    );
                  },
                  icon: const Icon(Icons.link, size: 16),
                  label: const Text('复制 Web 面板地址'),
                ),
              if (_gatewayApiToken != null && _gatewayApiToken!.isNotEmpty)
                OutlinedButton.icon(
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: _gatewayApiToken!));
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('已复制 Web Bearer Token')),
                    );
                  },
                  icon: const Icon(Icons.key_outlined, size: 16),
                  label: const Text('复制 Web Token'),
                ),
            ],
          ),
        ],
            const Divider(height: 24),
            Text(
              '📥 远程 / 快捷下卡 (Download eSIM)',
              style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _activationCodeController,
              enabled: !_downloadingProfile,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'LPA 激活码 (LPA:1\$smdp.address\$matchingId)',
                hintText: 'LPA:1\$rsp.truphone.com\$QRF-SPEEDTEST',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _confirmationCodeController,
              enabled: !_downloadingProfile,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: '确认码 Confirmation Code（选填）',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: _downloadingProfile ? null : _downloadProfileFromUi,
                  icon: _downloadingProfile
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.download_outlined),
                  label: const Text('立即下载安装 eSIM'),
                ),
                FilledButton.tonalIcon(
                  onPressed: _downloadingProfile
                      ? null
                      : () {
                          _activationCodeController.text =
                              'LPA:1\$rsp.truphone.com\$QRF-SPEEDTEST';
                          _downloadProfileFromUi(
                            overrideCode: 'LPA:1\$rsp.truphone.com\$QRF-SPEEDTEST',
                          );
                        },
                  icon: const Icon(Icons.rocket_launch_outlined),
                  label: const Text('一键下载 Speedtest 公开测试 eSIM'),
                ),
                OutlinedButton.icon(
                  onPressed: _downloadingProfile
                      ? null
                      : () {
                          _activationCodeController.text =
                              'LPA:1\$rsp.truphone.com\$QRF-SPEEDTEST';
                        },
                  icon: const Icon(Icons.edit_note_outlined),
                  label: const Text('填入 Speedtest 激活码'),
                ),
              ],
            ),
            if (_remoteOpStatus != null) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.secondaryContainer.withValues(alpha: 0.5),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  _remoteOpStatus!,
                  style: theme.textTheme.bodySmall,
                ),
              ),
            ],
            const Divider(height: 24),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '🗂️ 卡内 Profile 列表与安全删卡 (${_gatewayProfiles.length})',
                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                TextButton.icon(
                  onPressed: _loadingGatewayProfiles ? null : _loadGatewayProfiles,
                  icon: const Icon(Icons.sim_card_outlined, size: 16),
                  label: const Text('读取卡内列表'),
                ),
              ],
            ),
            if (_gatewayDefaultProfile != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  '🏠 当前默认回滚主卡: $_gatewayDefaultProfile',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.primary,
                  ),
                ),
              ),
            if (_gatewayProfiles.isEmpty)
              Text(
                '点击右上角“读取卡内列表”加载当前 eUICC 中的所有 Profile（也可直接在 Telegram 发送 /list、/download、/delete 操作）。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              )
            else
              ListView.separated(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                itemCount: _gatewayProfiles.length,
                separatorBuilder: (_, _) => const SizedBox(height: 8),
                itemBuilder: (context, index) {
                  final p = _gatewayProfiles[index];
                  final iccid = '${p['iccid'] ?? ''}';
                  final alias = '${p['alias'] ?? iccid}';
                  final suffix = '${p['iccidSuffix'] ?? ''}';
                  final active = p['enabled'] == true;
                  return Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.4),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '[${index + 1}] ${active ? "🟢 " : "⚪ "}$alias',
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              Text(
                                '尾号 $suffix · ${active ? "当前激活中" : "未启用"}',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (active)
                          OutlinedButton(
                            onPressed: _runningCardOp ? null : _setDefaultFromUi,
                            child: const Text('设为主卡'),
                          )
                        else ...[
                          OutlinedButton(
                            onPressed: _runningCardOp
                                ? null
                                : () => _switchProfileFromUi(iccid, alias),
                            child: const Text('启用'),
                          ),
                          const SizedBox(width: 6),
                          IconButton(
                            tooltip: '删除此卡片（二步确认）',
                            onPressed: _runningCardOp
                                ? null
                                : () => _deleteProfileFromUi(iccid, alias),
                            icon: Icon(
                              Icons.delete_forever_outlined,
                              color: theme.colorScheme.error,
                            ),
                          ),
                        ],
                      ],
                    ),
                  );
                },
              ),
            const Divider(height: 24),
            Text(
              '🤖 Telegram 远程下卡 / 删卡 / 切卡指令（点击可复制）：',
              style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final cmd in const [
                  ('/help', '📋 帮助菜单 (/help)'),
                  ('/list', '🗂️ 查卡列表 (/list)'),
                  ('/status', '📡 基带状态 (/status)'),
                  ('/use 1', '🔄 切卡 (/use <序号>)'),
                  ('/back', '🏠 切回主卡 (/back)'),
                  ('/default', '📌 设为主卡 (/default)'),
                  ('/download LPA:1\$', '📥 远程下卡 (/download)'),
                  ('/download_test', '🚀 下测试卡 (/download_test)'),
                  ('/delete 2', '🗑️ 远程删卡 (/delete <序号>)'),
                ])
                  ActionChip(
                    label: Text(cmd.$2, style: theme.textTheme.labelSmall),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: cmd.$1));
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('已复制 Telegram 指令: ${cmd.$1}')),
                      );
                    },
                  ),
              ],
            ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return StyledHeaderScaffold(
      title: l10n.smsRelayTitle,
      subtitle: l10n.smsRelaySubtitle,
      showBackButton: false,
      actions: [
        IconButton(
          onPressed: _loading ? null : _load,
          tooltip: l10n.refresh,
          icon: const Icon(Icons.refresh),
        ),
      ],
      body: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(16),
        children: [
          _buildCardContainer(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.privacy_tip_outlined,
                  color: Theme.of(context).colorScheme.primary,
                ),
                const SizedBox(width: 12),
                Expanded(child: Text(l10n.smsRelayPrivacy)),
              ],
            ),
          ),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 20),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (!_available)
            _buildUnavailableCard(l10n)
          else ...[
            if (!_permissionGranted) _buildPermissionCard(l10n),
            _buildCardContainer(
              child: Column(
                children: [
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(l10n.smsRelayForwardingEnabled),
                      value: _enabled,
                      onChanged: _onEnabledChanged,
                    ),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<String>(
                      // ignore: deprecated_member_use
                      value: _mode,
                      decoration: InputDecoration(
                        labelText: l10n.smsRelayDestination,
                        border: const OutlineInputBorder(),
                      ),
                      items: [
                        DropdownMenuItem(
                          value: SmsRelayMode.webhook,
                          child: Text(l10n.smsRelayWebhook),
                        ),
                        DropdownMenuItem(
                          value: SmsRelayMode.telegram,
                          child: Text(l10n.smsRelayTelegram),
                        ),
                        const DropdownMenuItem(
                          value: SmsRelayMode.cfWorker,
                          child: Text('Cloudflare 加密隧道 (Web接码)'),
                        ),
                      ],
                      onChanged: _saving ? null : _onModeChanged,
                    ),
                    const SizedBox(height: 10),
                    _buildDualDeliveryBanner(),
                    if (_mode == SmsRelayMode.webhook) ...[
                      const SizedBox(height: 12),
                      TextField(
                        controller: _endpointController,
                        keyboardType: TextInputType.url,
                        autocorrect: false,
                        textInputAction: TextInputAction.next,
                        decoration: InputDecoration(
                          labelText: l10n.smsRelayEndpoint,
                          hintText: l10n.smsRelayEndpointHint,
                          border: const OutlineInputBorder(),
                        ),
                      ),
                    ] else if (_mode == SmsRelayMode.cfWorker) ...[
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Theme.of(context).colorScheme.primaryContainer.withValues(alpha: 0.25),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.3)),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(Icons.shield_outlined, color: Theme.of(context).colorScheme.primary, size: 20),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                '端到端零知识加密：短信由手机本地 AES-256-GCM 加密，CF Worker 仅作盲中继。任意电脑/手机浏览器打开专属看板链接即可解密接码。',
                                style: TextStyle(fontSize: 12.5, height: 1.45, color: Theme.of(context).colorScheme.onSurfaceVariant),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _endpointController,
                        keyboardType: TextInputType.url,
                        autocorrect: false,
                        decoration: const InputDecoration(
                          labelText: 'Cloudflare Worker 节点地址',
                          hintText: 'https://sms-kv.758777.xyz',
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _cfChannelController,
                              decoration: const InputDecoration(
                                labelText: '通道 ID (Channel ID)',
                                hintText: '如: ch_abc12345',
                                border: OutlineInputBorder(),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton.tonal(
                            onPressed: _saving ? null : _generateRandomChannel,
                            child: const Text('随机生成'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                    ] else ...[
                      const SizedBox(height: 12),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(l10n.smsRelayTelegramSetupHelp),
                      ),
                      const SizedBox(height: 12),
                    ],
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _tokenController,
                            obscureText: true,
                            autocorrect: false,
                            enableSuggestions: false,
                            textInputAction: TextInputAction.done,
                            decoration: InputDecoration(
                              labelText: _mode == SmsRelayMode.telegram
                                  ? l10n.smsRelayBotToken
                                  : _mode == SmsRelayMode.cfWorker
                                      ? '隧道加密密钥 (AES-256 Secret Key)'
                                      : l10n.smsRelayToken,
                              hintText: _tokenConfigured
                                  ? (_mode == SmsRelayMode.cfWorker ? '已加密保存，留空保持原密钥' : l10n.smsRelayTokenHint)
                                  : null,
                              border: const OutlineInputBorder(),
                            ),
                          ),
                        ),
                        if (_mode == SmsRelayMode.cfWorker) ...[
                          const SizedBox(width: 8),
                          FilledButton.tonal(
                            onPressed: _saving ? null : _generateRandomSecret,
                            child: const Text('生成密钥'),
                          ),
                        ],
                      ],
                    ),
                    if (_tokenConfigured) ...[
                      const SizedBox(height: 8),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          _mode == SmsRelayMode.telegram
                              ? l10n.smsRelayTelegramTokenStored
                              : _mode == SmsRelayMode.cfWorker
                                  ? '隧道加密密钥已使用 Android Keystore 硬件安全模块加密存储。'
                                  : l10n.smsRelayTokenStored,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    ],
                    if (_mode == SmsRelayMode.cfWorker) ...[
                      const SizedBox(height: 14),
                      Card(
                        color: Theme.of(context).colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                        child: Padding(
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Icon(Icons.link_rounded, color: Theme.of(context).colorScheme.primary, size: 20),
                                  const SizedBox(width: 6),
                                  Text('网页专属接码看板链接', style: TextStyle(fontWeight: FontWeight.bold, color: Theme.of(context).colorScheme.onSurface)),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Text(
                                _getLiveWebUrl(masked: true),
                                style: TextStyle(fontSize: 12, fontFamily: 'monospace', color: Theme.of(context).colorScheme.primary),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              const SizedBox(height: 12),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  FilledButton.icon(
                                    icon: const Icon(Icons.copy_rounded, size: 16),
                                    label: const Text('复制链接'),
                                    onPressed: () {
                                      Clipboard.setData(ClipboardData(text: _getLiveWebUrl()));
                                      ScaffoldMessenger.of(context).showSnackBar(
                                        const SnackBar(content: Text('接码看板专属链接已复制到剪贴板！')),
                                      );
                                    },
                                  ),
                                  OutlinedButton.icon(
                                    icon: const Icon(Icons.open_in_browser_rounded, size: 16),
                                    label: const Text('打开看板'),
                                    onPressed: () async {
                                      final uri = Uri.tryParse(_getLiveWebUrl());
                                      if (uri == null || !uri.hasScheme) return;
                                      await launchUrl(uri, mode: LaunchMode.externalApplication);
                                    },
                                  ),
                                  OutlinedButton.icon(
                                    icon: _testingCfWorker
                                        ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                                        : const Icon(Icons.send_rounded, size: 16),
                                    label: const Text('测试通道'),
                                    onPressed: _saving || _testingCfWorker || !_cfTokenConfigured
                                        ? null
                                        : _testCfWorker,
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                    if (_mode == SmsRelayMode.telegram) ...[
                      const SizedBox(height: 12),
                      TextField(
                        controller: _chatIdController,
                        readOnly: _saving,
                        keyboardType: const TextInputType.numberWithOptions(signed: true),
                        autocorrect: false,
                        decoration: InputDecoration(
                          labelText: l10n.smsRelayPrivateChat,
                          border: const OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          OutlinedButton.icon(
                            onPressed: _saving || _discoveringChat
                                ? null
                                : _discoverTelegramChat,
                            icon: _discoveringChat
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.person_search_outlined),
                            label: Text(l10n.smsRelayFindPrivateChat),
                          ),
                          OutlinedButton.icon(
                            onPressed:
                                _saving ||
                                    _testingTelegram ||
                                    !_telegramTokenConfigured ||
                                    _chatIdController.text.isEmpty
                                ? null
                                : _testTelegram,
                            icon: _testingTelegram
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.send_outlined),
                            label: Text(l10n.smsRelayTestTelegram),
                          ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: FilledButton.icon(
                            onPressed: _saving ? null : _save,
                            icon: _saving
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.save_outlined),
                            label: Text(l10n.smsRelaySave),
                          ),
                        ),
                        if (_tokenConfigured) ...[
                          const SizedBox(width: 8),
                          IconButton(
                            tooltip: l10n.smsRelayForgetToken,
                            onPressed: _saving ? null : _clearToken,
                            icon: const Icon(Icons.delete_outline),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              _buildCardContainer(
                color: Theme.of(context).colorScheme.errorContainer.withValues(alpha: AppSettings().enableGlassUi ? 0.35 : 1.0),
                child: Text(_errorMessage(l10n)),
              ),
            ],
            const SizedBox(height: 12),
            _buildHistoryCard(l10n),
            const SizedBox(height: 12),
            _buildLinkageCard(),
            const SizedBox(height: 12),
            _buildRemoteOpsCard(),
          ],
        ],
      ),
    );
  }
}
