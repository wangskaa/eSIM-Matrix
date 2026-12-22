import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../adapter/euicc_adapter.dart';
import '../services/sim_pin_service.dart';

/// Interactive dialog for checking, unlocking, enabling/disabling, changing,
/// and PUK-unblocking SIM PIN1 on an external USB CCID / BLE reader.
class SimPinDialog extends StatefulWidget {
  const SimPinDialog({
    super.key,
    required this.adapter,
    required this.reader,
    this.iccid,
  });

  final Adapter adapter;
  final Reader reader;
  final String? iccid;

  static Future<void> show(
    BuildContext context, {
    required Adapter adapter,
    required Reader reader,
    String? iccid,
  }) => showDialog<void>(
    context: context,
    builder: (_) => SimPinDialog(
      adapter: adapter,
      reader: reader,
      iccid: iccid,
    ),
  );

  @override
  State<SimPinDialog> createState() => _SimPinDialogState();
}

class _SimPinDialogState extends State<SimPinDialog> {
  final SimPinService _service = const SimPinService();
  final _pinController = TextEditingController();
  final _newPinController = TextEditingController();
  final _pukController = TextEditingController();

  SimPinStatus? _status;
  bool _busy = false;
  bool _rememberPin = false;
  bool _allowLastAttempt = false;
  String? _feedback;
  bool _isError = false;
  int _mode = 0; // 0 = Verify / Toggle, 1 = Change PIN, 2 = PUK Unblock

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void dispose() {
    _pinController.dispose();
    _newPinController.dispose();
    _pukController.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    final iccid = widget.iccid;
    if (iccid != null && iccid.isNotEmpty) {
      final saved = await SimPinService.loadRememberedPin(iccid);
      if (saved != null && mounted) {
        setState(() {
          _pinController.text = saved;
          _rememberPin = true;
        });
      }
    }
    await _refreshStatus();
  }

  Future<void> _refreshStatus() async {
    setState(() {
      _busy = true;
      _feedback = null;
    });
    try {
      final status = await _service.checkStatus(widget.adapter, widget.reader);
      if (!mounted) return;
      setState(() {
        _status = status;
        if (status.state == SimPinState.pukRequired) {
          _mode = 2;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _feedback = '读取 PIN 状态失败: $e';
        _isError = true;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _verify() async {
    final pin = _pinController.text.trim();
    if (!SimPinService.isValidPin(pin)) {
      setState(() {
        _feedback = 'PIN 必须为 4–8 位数字。';
        _isError = true;
      });
      return;
    }
    setState(() {
      _busy = true;
      _feedback = null;
    });
    try {
      final res = await _service.verifyPin(
        widget.adapter,
        widget.reader,
        pin,
        allowLastAttempt: _allowLastAttempt,
      );
      if (res.state == SimPinState.verified && widget.iccid != null) {
        if (_rememberPin) {
          await SimPinService.saveRememberedPin(widget.iccid!, pin);
        } else {
          await SimPinService.clearRememberedPin(widget.iccid!);
        }
      }
      if (!mounted) return;
      setState(() {
        _status = res;
        _isError = res.state != SimPinState.verified;
        _feedback = res.state == SimPinState.verified
            ? 'PIN 解锁成功，可以继续使用 VoWiFi 或读取卡片。'
            : res.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _feedback = '验证失败: $e';
        _isError = true;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setPinEnabled(bool enabled) async {
    final pin = _pinController.text.trim();
    if (!SimPinService.isValidPin(pin)) {
      setState(() {
        _feedback = '请先输入当前 4–8 位 PIN 码。';
        _isError = true;
      });
      return;
    }
    setState(() {
      _busy = true;
      _feedback = null;
    });
    try {
      final res = await _service.setPinEnabled(
        widget.adapter,
        widget.reader,
        pin: pin,
        enabled: enabled,
      );
      if (!mounted) return;
      setState(() {
        _status = res;
        _isError = res.state != SimPinState.verified;
        _feedback = res.state == SimPinState.verified
            ? (enabled ? '已开启 SIM PIN 保护。' : '已关闭 SIM PIN 保护。')
            : res.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _feedback = '操作失败: $e';
        _isError = true;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _changePin() async {
    final oldPin = _pinController.text.trim();
    final newPin = _newPinController.text.trim();
    if (!SimPinService.isValidPin(oldPin) || !SimPinService.isValidPin(newPin)) {
      setState(() {
        _feedback = '旧 PIN 与新 PIN 均须为 4–8 位数字。';
        _isError = true;
      });
      return;
    }
    setState(() {
      _busy = true;
      _feedback = null;
    });
    try {
      final res = await _service.changePin(
        widget.adapter,
        widget.reader,
        oldPin: oldPin,
        newPin: newPin,
      );
      if (res.state == SimPinState.verified &&
          _rememberPin &&
          widget.iccid != null) {
        await SimPinService.saveRememberedPin(widget.iccid!, newPin);
      }
      if (!mounted) return;
      setState(() {
        _status = res;
        _isError = res.state != SimPinState.verified;
        _feedback = res.state == SimPinState.verified
            ? 'PIN 修改成功。'
            : res.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _feedback = '修改失败: $e';
        _isError = true;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _unblockWithPuk() async {
    final puk = _pukController.text.trim();
    final newPin = _newPinController.text.trim();
    if (!SimPinService.isValidPuk(puk) || !SimPinService.isValidPin(newPin)) {
      setState(() {
        _feedback = 'PUK 须为 8 位数字，新 PIN 须为 4–8 位数字。';
        _isError = true;
      });
      return;
    }
    setState(() {
      _busy = true;
      _feedback = null;
    });
    try {
      final res = await _service.unblockPin(
        widget.adapter,
        widget.reader,
        puk: puk,
        newPin: newPin,
      );
      if (res.state == SimPinState.verified &&
          _rememberPin &&
          widget.iccid != null) {
        await SimPinService.saveRememberedPin(widget.iccid!, newPin);
      }
      if (!mounted) return;
      setState(() {
        _status = res;
        _isError = res.state != SimPinState.verified;
        _feedback = res.state == SimPinState.verified
            ? 'PUK 解锁并重设 PIN 成功。'
            : res.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _feedback = 'PUK 解锁失败: $e';
        _isError = true;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _statusHeadline() {
    final s = _status;
    if (s == null) return '正在读取 PIN 状态…';
    return switch (s.state) {
      SimPinState.verified => '状态：已解锁 / 无需 PIN',
      SimPinState.pinRequired =>
        '状态：需要 PIN（剩余 ${s.remainingAttempts ?? "?"} 次机会）',
      SimPinState.pukRequired => '状态：PIN 已锁死，需要 8 位 PUK 解锁',
      SimPinState.disabled => '状态：此卡未开启 PIN 验证',
      SimPinState.unsupported => '此读卡器通道不支持 SIM PIN 管理',
      SimPinState.error => s.message ?? '查询异常',
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isLastAttempt = _status?.isLastAttempt == true;
    return AlertDialog(
      title: Row(
        children: [
          const Icon(Icons.pin_outlined, size: 22),
          const SizedBox(width: 8),
          const Expanded(child: Text('SIM PIN / PUK 管理')),
          IconButton(
            tooltip: '刷新状态',
            onPressed: _busy ? null : _refreshStatus,
            icon: const Icon(Icons.refresh, size: 20),
          ),
        ],
      ),
      content: SizedBox(
        width: 380,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.reader.name,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _statusHeadline(),
                      style: theme.textTheme.titleSmall,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              SegmentedButton<int>(
                segments: const [
                  ButtonSegment(value: 0, label: Text('解锁/开关')),
                  ButtonSegment(value: 1, label: Text('改 PIN')),
                  ButtonSegment(value: 2, label: Text('PUK 解锁')),
                ],
                selected: {_mode},
                onSelectionChanged: _busy
                    ? null
                    : (sel) => setState(() {
                        _mode = sel.first;
                        _feedback = null;
                      }),
              ),
              const SizedBox(height: 12),
              if (_mode == 0 || _mode == 1)
                TextField(
                  controller: _pinController,
                  enabled: !_busy,
                  obscureText: true,
                  keyboardType: TextInputType.number,
                  inputFormatters: [
                    FilteringTextInputFormatter.digitsOnly,
                    LengthLimitingTextInputFormatter(8),
                  ],
                  decoration: InputDecoration(
                    labelText: _mode == 1 ? '当前 PIN (4–8 位)' : 'SIM PIN (4–8 位)',
                    border: const OutlineInputBorder(),
                  ),
                ),
              if (_mode == 2) ...[
                TextField(
                  controller: _pukController,
                  enabled: !_busy,
                  keyboardType: TextInputType.number,
                  inputFormatters: [
                    FilteringTextInputFormatter.digitsOnly,
                    LengthLimitingTextInputFormatter(8),
                  ],
                  decoration: const InputDecoration(
                    labelText: '8 位 PUK 码',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
              ],
              if (_mode == 1 || _mode == 2) ...[
                if (_mode == 1) const SizedBox(height: 10),
                TextField(
                  controller: _newPinController,
                  enabled: !_busy,
                  obscureText: true,
                  keyboardType: TextInputType.number,
                  inputFormatters: [
                    FilteringTextInputFormatter.digitsOnly,
                    LengthLimitingTextInputFormatter(8),
                  ],
                  decoration: const InputDecoration(
                    labelText: '新 PIN (4–8 位)',
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
              if (widget.iccid != null && widget.iccid!.isNotEmpty) ...[
                const SizedBox(height: 6),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: _rememberPin,
                  onChanged: _busy
                      ? null
                      : (v) => setState(() => _rememberPin = v == true),
                  title: const Text('在本机记住此卡 PIN', style: TextStyle(fontSize: 13)),
                  subtitle: const Text(
                    '仅保存在本机，不会上传到任何服务器',
                    style: TextStyle(fontSize: 11),
                  ),
                ),
              ],
              if (isLastAttempt && _mode == 0) ...[
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: _allowLastAttempt,
                  onChanged: _busy
                      ? null
                      : (v) => setState(() => _allowLastAttempt = v == true),
                  title: Text(
                    '仅剩最后 1 次机会：确认提交（输错将锁死并需要 PUK）',
                    style: TextStyle(
                      fontSize: 12,
                      color: theme.colorScheme.error,
                    ),
                  ),
                ),
              ],
              if (_feedback != null) ...[
                const SizedBox(height: 8),
                Text(
                  _feedback!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: _isError
                        ? theme.colorScheme.error
                        : theme.colorScheme.primary,
                  ),
                ),
              ],
              if (_busy) ...[
                const SizedBox(height: 12),
                const LinearProgressIndicator(),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
        if (_mode == 0) ...[
          OutlinedButton(
            onPressed: _busy ? null : () => _setPinEnabled(false),
            child: const Text('关闭 PIN'),
          ),
          OutlinedButton(
            onPressed: _busy ? null : () => _setPinEnabled(true),
            child: const Text('开启 PIN'),
          ),
          FilledButton(
            onPressed: _busy ? null : _verify,
            child: const Text('验证解锁'),
          ),
        ] else if (_mode == 1)
          FilledButton(
            onPressed: _busy ? null : _changePin,
            child: const Text('修改 PIN'),
          )
        else
          FilledButton(
            onPressed: _busy ? null : _unblockWithPuk,
            child: const Text('PUK 解锁'),
          ),
      ],
    );
  }
}
