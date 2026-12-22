import 'package:flutter/services.dart' show PlatformException;

import '../adapter/composite_adapter.dart';
import '../adapter/euicc_adapter.dart';
import '../adapter/omapi/omapi_safety.dart';
import '../adapter/se_hal_adapter.dart';
import '../logic/profile_manager.dart';
import '../models/euicc_profile.dart';
import '../plugins/build_plugin_registry.dart';
import '../services/network_status_service.dart';
import '../services/notification_service.dart';
import '../services/profile_metadata_service.dart';
import '../services/vowifi_platform_service.dart';
import '../settings/app_settings.dart';
import '../utils/apdu_exception.dart';
import '../utils/error_codes.dart';
import '../utils/foreground_card_session.dart';
import '../utils/profile_tag_utils.dart';
import 'transfer_downloader.dart';

enum _EstkSe1ProbeOutcome {
  supported,
  unsupported,
  inconclusive,
}
class RemoteProfileEntry {
  const RemoteProfileEntry({
    required this.iccid,
    required this.rawIccid,
    required this.alias,
    required this.enabled,
  });

  final String iccid;
  final String rawIccid;
  final String alias;
  final bool enabled;
}

class RemoteCardResourceInfo {
  const RemoteCardResourceInfo({
    this.eid,
    this.freeNonVolatileMemoryBytes,
    this.freeVolatileMemoryBytes,
  });

  final String? eid;
  final int? freeNonVolatileMemoryBytes;
  final int? freeVolatileMemoryBytes;

  Map<String, Object?> toJson() => {
    'eid': eid,
    'freeNonVolatileMemoryBytes': freeNonVolatileMemoryBytes,
    'freeVolatileMemoryBytes': freeVolatileMemoryBytes,
  };
}

class RemoteReaderEntry {
  const RemoteReaderEntry({
    required this.id,
    required this.name,
    required this.selected,
  });

  final String id;
  final String name;
  final bool selected;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'selected': selected,
  };
}

abstract interface class RemoteProfileControl {
  String? get selectedReaderId;
  int? get networkSlotIndex;
  Stream<NetworkStatusUpdate> get networkUpdates;
  Future<void> refreshNetworkStatus();
  Future<List<RemoteProfileEntry>> listProfiles();
  Future<void> enableProfile(String iccid);
  Future<String> downloadProfile(
    String activationCode, {
    String? confirmationCode,
    void Function(String message)? onStatus,
  });
  Future<void> deleteProfile(String iccid);
  Future<void> purgeSwitchNotifications();
  Future<RemoteCardResourceInfo> getCardResourceInfo() async =>
      const RemoteCardResourceInfo();
  Future<void> renameProfile(String iccid, String nickname) async =>
      throw UnsupportedError('renameProfile');
  Future<List<RemoteReaderEntry>> listReaders() async =>
      const <RemoteReaderEntry>[];
  Future<RemoteReaderEntry> selectReader(String selector) async =>
      throw UnsupportedError('selectReader');
  Future<bool> accelerateNetworkSearch() async => false;
  Future<VowifiStatus?> vowifiStatus() async => null;
  Future<VowifiStatus?> setVowifiEnabled(bool enabled) async => null;
  Future<VowifiStatus?> setVowifiMode(VowifiCallingMode mode) async => null;
  Future<VowifiStatus?> setVowifiRoamingEnabled(bool enabled) async => null;
  Future<bool> reloadVowifi() async => false;
}
class LpaRemoteProfileControl implements RemoteProfileControl {
  LpaRemoteProfileControl({Adapter? adapter})
    : _adapter = adapter ?? CompositeAdapter() {
    _manager = ProfileManager(_adapter);
    for (final plugin in BuildPluginRegistry.createSessionPlugins()) {
      _manager.addSessionPlugin(plugin);
    }
  }

  final Adapter _adapter;
  late final ProfileManager _manager;
  final NetworkStatusService _networkStatus = const NetworkStatusService();
  final VowifiService _vowifi = const VowifiService();
  List<RemoteProfileEntry>? _cachedProfiles;
  RemoteCardResourceInfo? _cachedResourceInfo;
  String? _cachedReaderId;
  String? _cachedWorkingAid;
  DateTime? _profilesCachedAt;
  DateTime? _resourceCachedAt;
  final Map<String, String> _lastOpenedAidByReader = {};
  final Map<String, String> _lastOpenedAtrByReader = {};
  final Map<String, String> _lastOpenedEidByReader = {};
  final Map<String, bool> _estkSe1ProbeCache = {};
  @override
  String? get selectedReaderId => AppSettings().lastSelectedReader;

  @override
  int? get networkSlotIndex => _slotIndex(selectedReaderId);

  @override
  Stream<NetworkStatusUpdate> get networkUpdates => _networkStatus.updates;

  @override
  Future<void> refreshNetworkStatus() async {
    final update = await _networkStatus.refresh();
    if (update != null) _lastSubscriptions = update.subscriptions;
  }

  @override
  Future<bool> accelerateNetworkSearch() =>
      _networkStatus.accelerateNetworkSearch();

  @override
  Future<VowifiStatus?> vowifiStatus() =>
      _vowifi.status(subscriptionId: _vowifiSubscriptionId());

  @override
  Future<VowifiStatus?> setVowifiEnabled(bool enabled) {
    final subId = _vowifiSubscriptionId();
    if (subId == null) return Future<VowifiStatus?>.value(null);
    return _vowifi.setEnabled(subscriptionId: subId, enabled: enabled);
  }

  @override
  Future<VowifiStatus?> setVowifiMode(VowifiCallingMode mode) {
    final subId = _vowifiSubscriptionId();
    if (subId == null) return Future<VowifiStatus?>.value(null);
    return _vowifi.setMode(subscriptionId: subId, mode: mode);
  }

  @override
  Future<VowifiStatus?> setVowifiRoamingEnabled(bool enabled) {
    final subId = _vowifiSubscriptionId();
    if (subId == null) return Future<VowifiStatus?>.value(null);
    return _vowifi.setRoamingEnabled(subscriptionId: subId, enabled: enabled);
  }

  @override
  Future<bool> reloadVowifi() => _vowifi.reloadIms();

  /// The subscription the selected reader is serving.
  ///
  /// VoWiFi is a per-subscription setting, so writing it against the wrong
  /// subscription would silently configure the other SIM. The reader name
  /// carries the slot (`omapi:SIM2`), and the slot maps to the active
  /// subscription; when neither resolves there is no safe default, so the
  /// caller gets null rather than a guess.
  int? _vowifiSubscriptionId() {
    final slot = networkSlotIndex;
    if (slot != null) {
      for (final subscription in _lastSubscriptions) {
        if (subscription.slotIndex == slot) return subscription.subscriptionId;
      }
    }
    return _lastSubscriptions.length == 1
        ? _lastSubscriptions.single.subscriptionId
        : null;
  }

  List<NetworkStatusSubscription> _lastSubscriptions =
      const <NetworkStatusSubscription>[];

  @override
  Future<List<RemoteProfileEntry>> listProfiles() async {
    final reader = await _selectedReader();
    final profiles = await _readProfiles(reader);
    _cachedProfiles = profiles;
    _cachedReaderId = reader.id;
    _cachedWorkingAid = _manager.getWorkingAid(reader.id)?.toUpperCase();
    _profilesCachedAt = DateTime.now();
    return profiles;
  }
  @override
  Future<void> enableProfile(String iccid) async {
    ForegroundCardSession.begin();
    try {
      final reader = await _selectedReader();
      _syncEstkWorkingAidFromSettings(reader.id);
      final currentWorkingAid = _manager.getWorkingAid(reader.id)?.toUpperCase();
      final now = DateTime.now();
      final profiles = (_cachedProfiles != null &&
              _cachedReaderId == reader.id &&
              _adapter.connectedReader?.id == reader.id &&
              _cachedWorkingAid == currentWorkingAid &&
              _profilesCachedAt != null &&
              now.difference(_profilesCachedAt!) < const Duration(seconds: 10))
          ? _cachedProfiles!
          : await _readProfiles(reader);
      final candidates = profiles.where((profile) => profile.iccid == iccid).toList();
      final target = candidates.isEmpty ? null : candidates.first;
      if (target == null) throw StateError('profile_not_found');
      if (target.enabled) return;

      if (reader.source is SeHalAdapter) {
        await _adapter.runExclusive(() async {
          await _adapter.connect(reader);
          final updated = await _manager.switchHalProfileAndVerify(target.iccid, true);
          if (!updated.any((profile) => profile.iccid == target.iccid && profile.enabled)) {
            throw StateError('profile_enable_not_verified');
          }
        });
        _cachedProfiles = null;
        return;
      }

      Future<void> submitEnable() async {
        var refreshRequested = false;
        await _adapter.runExclusive(() async {
          await _adapter.connect(reader);
          _syncEstkWorkingAidFromSettings(reader.id);
          var switchMarkerSet = false;
          try {
            await _adapter.setProfileSwitchInProgress(true);
            switchMarkerSet = true;
            final channel = await _openVerifiedSessionLocked(
              reader,
              allowFallbackOnUnsupported: false,
            );
            try {
              final isRefresh = await _manager.enableProfile(
                target.rawIccid,
                useChannel: channel,
              );
              if (isRefresh) {
                refreshRequested = true;
              }
            } finally {
              try {
                await channel.close();
              } catch (closeError) {
                if (isOmapiSessionCorruptedError(closeError)) rethrow;
              }
            }
          } finally {
            if (switchMarkerSet) {
              await _adapter.setProfileSwitchInProgress(false);
            }
          }
        });
        if (refreshRequested) {
          await _adapter.proactiveRefresh();
        }
      }

      try {
        await submitEnable();
        _cachedProfiles = null;
        return;
      } catch (error) {
        if (!_isTransientSwitchError(error)) rethrow;
        // A profile switch power-cycles the SIM, so the SE service answers
        // "Secure Element is not present" for a while afterwards. A fixed 1.5s
        // pause is shorter than that window, so wait for the card itself.
        final recovered = await _waitForSecureElement(reader);
        if (!recovered) {
          throw AppException(
            AppErrorCode.ERROR_OMAPI_READER_NOT_AVAILABLE,
            message: 'The eUICC did not come back after the reset',
            originalError: error,
          );
        }
        try {
          await _adapter.reconnect();
        } catch (reconnectError) {
          if (!_isTransientSwitchError(reconnectError)) rethrow;
        }
        try {
          final current = await _readProfiles(reader);
          if (current.where((p) => p.iccid == target.iccid).firstOrNull?.enabled == true) {
            _cachedProfiles = null;
            return;
          }
        } catch (readError) {
          if (!_isTransientSwitchError(readError)) rethrow;
        }
        await submitEnable();
        _cachedProfiles = null;
      }
    } finally {
      ForegroundCardSession.end();
    }
  }

  @override
  Future<String> downloadProfile(
    String activationCode, {
    String? confirmationCode,
    void Function(String message)? onStatus,
  }) async {
    ForegroundCardSession.begin();
    try {
      final reader = await _selectedReader();
      _syncEstkWorkingAidFromSettings(reader.id);
      final downloader = TransferDownloader(
        manager: _manager,
        adapter: _adapter,
        reader: reader,
      );
      final result = await downloader.downloadInstallEnable(
        activationCode: activationCode,
        confirmationCode: confirmationCode,
        enableAfterInstall: false,
        openSession: () => _openVerifiedSessionLocked(
          reader,
          allowFallbackOnUnsupported: false,
        ),
        onStatus: onStatus,
      );
      _cachedProfiles = null;
      _cachedResourceInfo = null;
      _resourceCachedAt = null;
      return result.iccid ?? '';
    } finally {
      ForegroundCardSession.end();
    }
  }

  @override
  Future<void> deleteProfile(String iccid) async {
    ForegroundCardSession.begin();
    try {
      final reader = await _selectedReader();
      final profiles = await _readProfiles(reader);
      final target = profiles.where((p) => p.iccid == iccid).firstOrNull;
      if (target == null) throw StateError('profile_not_found');
      if (target.enabled) {
        throw StateError('cannot_delete_active_profile');
      }

      await _adapter.runExclusive(() async {
        await _adapter.connect(reader);
        final channel = await _openVerifiedSessionLocked(
          reader,
          allowFallbackOnUnsupported: false,
        );
        try {
          await _manager.deleteProfile(target.rawIccid, useChannel: channel);
          final settings = AppSettings();
          if (settings.notifProcessAfterDeletion &&
              settings.isAnyNotificationProcessingEnabled) {
            try {
              await NotificationService().processPendingNotifications(
                _manager,
                channel,
                readerName: reader.id,
                autoSendInstall: settings.notifAutoSendInstall,
                autoRemoveInstall: settings.notifAutoRemoveInstall,
                autoSendEnable: settings.notifAutoSendEnable,
                autoRemoveEnable: settings.notifAutoRemoveEnable,
                deleteWithoutSendingEnable: settings.notifDeleteWithoutSendingEnable,
                autoSendDisable: settings.notifAutoSendDisable,
                autoRemoveDisable: settings.notifAutoRemoveDisable,
                deleteWithoutSendingDisable: settings.notifDeleteWithoutSendingDisable,
                autoSendDelete: settings.notifAutoSendDelete,
                autoRemoveDelete: settings.notifAutoRemoveDelete,
              );
            } catch (_) {}
          }
        } finally {
          try {
            await channel.close();
          } catch (_) {}
        }
      });
      _cachedProfiles = null;
      _cachedResourceInfo = null;
      _resourceCachedAt = null;
    } finally {
      ForegroundCardSession.end();
    }
  }

  @override
  Future<void> purgeSwitchNotifications() async {
    final settings = AppSettings();
    if (!settings.notifProcessAfterSwitch ||
        !settings.isAnyNotificationProcessingEnabled ||
        ForegroundCardSession.isOpen) {
      return;
    }
    try {
      final reader = await _selectedReader();
      await _adapter.runExclusive(() async {
        if (ForegroundCardSession.isOpen) return;
        await _adapter.connect(reader);
        final channel = await _openVerifiedSessionLocked(reader);
        try {
          await NotificationService().processPendingNotifications(
            _manager,
            channel,
            readerName: reader.id,
            autoSendInstall: settings.notifAutoSendInstall,
            autoRemoveInstall: settings.notifAutoRemoveInstall,
            autoSendEnable: settings.notifAutoSendEnable,
            autoRemoveEnable: settings.notifAutoRemoveEnable,
            deleteWithoutSendingEnable: settings.notifDeleteWithoutSendingEnable,
            autoSendDisable: settings.notifAutoSendDisable,
            autoRemoveDisable: settings.notifAutoRemoveDisable,
            deleteWithoutSendingDisable: settings.notifDeleteWithoutSendingDisable,
            autoSendDelete: settings.notifAutoSendDelete,
            autoRemoveDelete: settings.notifAutoRemoveDelete,
          );
        } finally {
          try {
            await channel.close();
          } catch (_) {}
        }
      });
    } catch (_) {}
  }

  @override
  Future<RemoteCardResourceInfo> getCardResourceInfo() async {
    try {
      final reader = await _selectedReader();
      _syncEstkWorkingAidFromSettings(reader.id);
      final currentWorkingAid = _manager.getWorkingAid(reader.id)?.toUpperCase();
      final now = DateTime.now();
      if (_cachedResourceInfo != null &&
          _cachedReaderId == reader.id &&
          _cachedWorkingAid == currentWorkingAid &&
          _resourceCachedAt != null &&
          now.difference(_resourceCachedAt!) < const Duration(seconds: 30)) {
        return _cachedResourceInfo!;
      }
      return await _adapter.runExclusive(() async {
        await _adapter.connect(reader);
        final channel = await _openVerifiedSessionLocked(reader);
        try {
          final info = await _readResourceInfoOnChannel(channel);
          _cachedResourceInfo = info;
          _cachedReaderId = reader.id;
          _cachedWorkingAid = _manager.getWorkingAid(reader.id)?.toUpperCase();
          _resourceCachedAt = DateTime.now();
          final openedAid = channel.aid?.toUpperCase();
          if (openedAid != null && openedAid.isNotEmpty) {
            _recordLastOpenedChannel(
              reader.id,
              aid: openedAid,
              eid: info.eid,
            );
          }
          return info;
        } finally {
          try {
            await channel.close();
          } catch (_) {}
        }
      });
    } catch (_) {
      return _cachedResourceInfo ?? const RemoteCardResourceInfo();
    }
  }

  @override
  Future<void> renameProfile(String iccid, String nickname) async {
    final trimmed = nickname.trim();
    if (trimmed.isEmpty) throw StateError('invalid_nickname');
    ForegroundCardSession.begin();
    try {
      final reader = await _selectedReader();
      await _adapter.runExclusive(() async {
        await _adapter.connect(reader);
        final channel = await _openVerifiedSessionLocked(
          reader,
          allowFallbackOnUnsupported: false,
        );
        try {
          final rawProfiles = await _manager.listProfiles(
            useChannel: channel,
            requireKnownState: true,
          );
          final target = rawProfiles.where((p) => p.iccid == iccid).firstOrNull;
          if (target == null) throw StateError('profile_not_found');
          final parsed = ProfileTagUtils.parse(target.nickname);
          final fullNickname = ProfileTagUtils.format(trimmed, parsed.tags);
          await _manager.renameProfile(
            target.iccid,
            fullNickname,
            useChannel: channel,
          );
          try {
            final metaService = await ProfileMetadataService.getInstance();
            final existing = await metaService.getProfile(target.iccid);
            if (existing != null) {
              await metaService.saveProfile(
                iccid: target.iccid,
                nickname: fullNickname,
                name: existing.name,
                providerName: existing.providerName,
                mcc: existing.mcc,
                mnc: existing.mnc,
                enabled: existing.enabled,
                profileClass: existing.profileClass,
                profileSize: existing.profileSize,
                gid1: existing.gid1,
                gid2: existing.gid2,
                tags: parsed.tags.map((t) => t.raw).toList(),
                eid: existing.eid,
              );
            }
          } catch (_) {}
        } finally {
          try {
            await channel.close();
          } catch (_) {}
        }
      });
      _cachedProfiles = null;
    } finally {
      ForegroundCardSession.end();
    }
  }

  static const String _estkAidSe0 = 'A06573746B6D65FFFF4953442D522030';
  static const String _estkAidSe1 = 'A06573746B6D65FFFF4953442D522031';
  static const String _noAtrFallbackKey = '__NO_ATR__';

  void _clearCachedDataForReader(String readerId) {
    if (_cachedReaderId == readerId) {
      _cachedProfiles = null;
      _cachedResourceInfo = null;
      _cachedWorkingAid = null;
      _profilesCachedAt = null;
      _resourceCachedAt = null;
    }
  }

  void _invalidateLastOpenedCache(String readerId) {
    _lastOpenedAidByReader.remove(readerId);
    _lastOpenedAtrByReader.remove(readerId);
    _lastOpenedEidByReader.remove(readerId);
    _clearCachedDataForReader(readerId);
  }

  void _recordLastOpenedChannel(
    String readerId, {
    required String aid,
    String? eid,
  }) {
    final normalizedAid = aid.toUpperCase();
    final previousEid = _lastOpenedEidByReader[readerId]?.toUpperCase();
    _lastOpenedAidByReader[readerId] = normalizedAid;
    final liveAtr = (_adapter.connectedReader?.id == readerId
            ? _adapter.lastAtr
            : null)
        ?.toUpperCase();
    if (liveAtr != null && liveAtr.isNotEmpty) {
      _lastOpenedAtrByReader[readerId] = liveAtr;
    } else {
      _lastOpenedAtrByReader.remove(readerId);
    }
    final normalizedEid = eid?.toUpperCase();
    if (normalizedEid != null && normalizedEid.isNotEmpty) {
      _lastOpenedEidByReader[readerId] = normalizedEid;
      if (_adapter.connectedReader?.id == readerId) {
        _adapter.currentEid = normalizedEid;
      }
      if (previousEid != null &&
          previousEid.isNotEmpty &&
          previousEid != normalizedEid) {
        _estkSe1ProbeCache.removeWhere(
          (key, _) => key.startsWith('$readerId|'),
        );
      }
    } else {
      _lastOpenedEidByReader.remove(readerId);
    }
  }

  /// True when the connected reader's card identity changed or cannot be
  /// verified (for example, on ROMs that omit `session.atr`).
  bool _hasAtrChangedForReader(String readerId) {
    if (_adapter.connectedReader?.id != readerId) return false;
    final liveAtr = (_adapter.lastAtr ?? '').toUpperCase();
    final savedAtr = (_lastOpenedAtrByReader[readerId] ?? '').toUpperCase();
    if (liveAtr.isEmpty) {
      // Without a live ATR we cannot confirm whether the card in this slot was
      // hot-swapped (Adapter.currentEid is not cleared by disconnect()), so
      // force cache invalidation and re-probing.
      return true;
    }
    if (savedAtr.isNotEmpty && liveAtr != savedAtr) {
      return true;
    }
    if (savedAtr.isEmpty && _lastOpenedAidByReader.containsKey(readerId)) {
      return true;
    }
    final liveEid = (_adapter.currentEid ?? '').toUpperCase();
    final savedEid = (_lastOpenedEidByReader[readerId] ?? '').toUpperCase();
    return liveEid.isNotEmpty && savedEid.isNotEmpty && liveEid != savedEid;
  }

  String? _validLastOpenedAid(String readerId) {
    if (_hasAtrChangedForReader(readerId)) {
      _invalidateLastOpenedCache(readerId);
      return null;
    }
    return _lastOpenedAidByReader[readerId];
  }

  String? _syncEstkWorkingAidFromSettings(String readerId) {
    final connected = _adapter.connectedReader?.id == readerId;
    final atr = connected ? (_adapter.lastAtr ?? '').toUpperCase() : '';
    final atrKey = atr.isNotEmpty ? atr : _noAtrFallbackKey;
    final persisted = connected
        ? AppSettings().getPreferredEstkAid(readerId, atrKey)?.toUpperCase()
        : AppSettings()
              .getPreferredEstkAid(readerId, _noAtrFallbackKey)
              ?.toUpperCase();
    final currentWorking = _manager.getWorkingAid(readerId)?.toUpperCase();
    if (persisted != null &&
        (persisted == _estkAidSe0 || persisted == _estkAidSe1)) {
      final lastOpened = _validLastOpenedAid(readerId)?.toUpperCase();
      if (currentWorking != persisted ||
          (lastOpened != null && lastOpened != persisted)) {
        _manager.setWorkingAid(readerId, persisted);
        _lastOpenedAidByReader[readerId] = persisted;
        if (atr.isNotEmpty) {
          _lastOpenedAtrByReader[readerId] = atr;
        } else {
          _lastOpenedAtrByReader.remove(readerId);
        }
        _lastOpenedEidByReader.remove(readerId);
        _cachedProfiles = null;
        _cachedResourceInfo = null;
        _cachedWorkingAid = null;
        _profilesCachedAt = null;
        _resourceCachedAt = null;
      }
      return persisted;
    }
    if (currentWorking == _estkAidSe0 || currentWorking == _estkAidSe1) {
      return currentWorking;
    }
    return null;
  }

  Future<bool> _isEstkMaxByPluginOrSettings(String? eid, String? aid) async {
    final normalizedAid = aid?.toUpperCase();
    if (normalizedAid == _estkAidSe0 || normalizedAid == _estkAidSe1) {
      return true;
    }
    if (eid == null || eid.isEmpty) return false;
    if (AppSettings().isEstkMax(eid)) return true;
    for (final plugin in BuildPluginRegistry.createSessionPlugins()) {
      final caps = await plugin.probeReaderCapabilities(eid, aid);
      if (caps != null && caps['isEstkMax'] == true) {
        return true;
      }
    }
    return false;
  }

  static bool _isDefinitiveAidNotFoundError(Object error) {
    if (error is AppException) {
      if (error.code == AppErrorCode.ERROR_APPLICATION_NOT_FOUND ||
          error.code == AppErrorCode.ERROR_ESTK_MAX_NOT_FOUND ||
          error.code == AppErrorCode.ERROR_CARD_UNSUPPORTED) {
        return true;
      }
      final original = error.originalError;
      if (original is Object) {
        return _isDefinitiveAidNotFoundError(original);
      }
      return false;
    }
    if (error is ApduException) {
      return error.sw1 == 0x6A && (error.sw2 == 0x82 || error.sw2 == 0x81);
    }
    if (error is PlatformException) {
      final details = error.details;
      if (details is Map && details['reason'] == 'AID_NOT_FOUND') {
        return true;
      }
      if (error.code == 'CHANNEL_FAILED') {
        final msg = (error.message ?? '').toLowerCase();
        if (msg.contains('nosuchelement') ||
            msg.contains('no such element') ||
            msg.contains('application not found') ||
            msg.contains('applet not found') ||
            msg.contains('aid not found') ||
            msg.contains('6a82') ||
            msg.contains('6a81')) {
          return true;
        }
      }
      return false;
    }
    if (error is StateError) {
      final msg = error.message.toLowerCase();
      return msg == 'estk_chip_unavailable' ||
          msg.startsWith('no_matching_aid:');
    }
    return false;
  }

  Future<_EstkSe1ProbeOutcome> _probeEstkSe1Locked(
    Reader reader, {
    bool ensureConnected = true,
  }) async {
    if (ensureConnected || _adapter.connectedReader?.id != reader.id) {
      try {
        await _adapter.connect(reader);
      } catch (_) {
        return _EstkSe1ProbeOutcome.inconclusive;
      }
    }
    try {
      final probe = await _adapter.openChannel(aids: const [_estkAidSe1]);
      try {
        return probe.aid?.toUpperCase() == _estkAidSe1
            ? _EstkSe1ProbeOutcome.supported
            : _EstkSe1ProbeOutcome.unsupported;
      } finally {
        try {
          await probe.close();
        } catch (_) {}
      }
    } catch (error) {
      return _isDefinitiveAidNotFoundError(error)
          ? _EstkSe1ProbeOutcome.unsupported
          : _EstkSe1ProbeOutcome.inconclusive;
    }
  }

  Future<bool> _detectEstkOnReader(Reader reader) async {
    if (reader.source is SeHalAdapter) return false;
    if (reader.isEstkMax) return true;

    if (_adapter.connectedReader?.id != reader.id &&
        !ForegroundCardSession.isOpen &&
        reader.id.toLowerCase().startsWith('omapi:')) {
      // Lightweight session connect for local built-in OMAPI slots when no
      // card transaction is running. Never auto-connect BLE or remote readers.
      try {
        await _adapter.runExclusive(() async {
          await _adapter.connect(reader);
        });
      } catch (_) {}
    }

    final connected = _adapter.connectedReader?.id == reader.id;
    final atr = connected ? (_adapter.lastAtr ?? '').toUpperCase() : '';
    final atrChanged = _hasAtrChangedForReader(reader.id);
    if (atr.contains('6573746B')) {
      return true;
    }

    final activeAid =
        (_validLastOpenedAid(reader.id) ??
                (connected && !atrChanged ? _adapter.connectedReader?.aid : null) ??
                (atrChanged ? null : _manager.getWorkingAid(reader.id)) ??
                '')
            .toUpperCase();
    if (activeAid == _estkAidSe0 || activeAid == _estkAidSe1) {
      return true;
    }

    final candidateEid = atrChanged
        ? null
        : ((_cachedReaderId == reader.id ? _cachedResourceInfo?.eid : null) ??
              (connected ? _adapter.currentEid : null) ??
              reader.eid ??
              AppSettings().getPersistedEid(reader.id));
    if (await _isEstkMaxByPluginOrSettings(candidateEid, activeAid)) {
      return true;
    }

    // Some Android ROMs hide session.atr (empty) or ESTK MAX runs with a
    // standard/masked ATR that does not contain "estk". Probe SE1 AID once per
    // reader/ATR/EID when ATR is available; when ATR is empty, re-probe the
    // live card because ATR cannot detect hot-swaps.
    if (!ForegroundCardSession.isOpen &&
        reader.id.toLowerCase().startsWith('omapi:')) {
      final canCacheInitialProbe = atr.isNotEmpty;
      final initialProbeKey = '${reader.id}|$atr|${candidateEid ?? ''}';
      if (canCacheInitialProbe) {
        final cachedProbe = _estkSe1ProbeCache[initialProbeKey];
        if (cachedProbe != null) return cachedProbe;
      }
      var probeOutcome = _EstkSe1ProbeOutcome.inconclusive;
      try {
        probeOutcome = await _adapter.runExclusive(
          () => _probeEstkSe1Locked(reader),
        );
      } catch (_) {
        probeOutcome = _EstkSe1ProbeOutcome.inconclusive;
      }
      final effectiveAtr =
          (_adapter.connectedReader?.id == reader.id ? _adapter.lastAtr : null)
              ?.toUpperCase() ??
          atr;
      final canCacheProbe = effectiveAtr.isNotEmpty;
      final probeKey = '${reader.id}|$effectiveAtr|${candidateEid ?? ''}';
      if (probeOutcome == _EstkSe1ProbeOutcome.supported) {
        if (canCacheProbe) {
          _estkSe1ProbeCache[probeKey] = true;
        }
        if (candidateEid != null && candidateEid.isNotEmpty) {
          await AppSettings().markAsEstkMax(candidateEid);
        }
        return true;
      }
      if (probeOutcome == _EstkSe1ProbeOutcome.unsupported) {
        if (canCacheProbe) {
          _estkSe1ProbeCache[probeKey] = false;
        }
        if (atrChanged || effectiveAtr.isEmpty) {
          final working = _manager.getWorkingAid(reader.id)?.toUpperCase();
          if (working == _estkAidSe0 || working == _estkAidSe1) {
            _manager.clearWorkingAid(reader.id);
          }
          if (effectiveAtr.isEmpty) {
            await AppSettings().clearPreferredEstkAid(
              reader.id,
              _noAtrFallbackKey,
            );
          }
        }
        return false;
      }
      // Transient communication failure (for example during SIM reset):
      // never cache a negative probe result and preserve any saved ESTK
      // selection so subsequent reads stay on the chosen chip and can retry.
      final atrKey = effectiveAtr.isNotEmpty ? effectiveAtr : _noAtrFallbackKey;
      final persisted = AppSettings()
          .getPreferredEstkAid(reader.id, atrKey)
          ?.toUpperCase();
      if (persisted == _estkAidSe0 || persisted == _estkAidSe1) {
        return true;
      }
      if (!atrChanged || effectiveAtr.isEmpty) {
        final working = _manager.getWorkingAid(reader.id)?.toUpperCase();
        if (working == _estkAidSe0 || working == _estkAidSe1) {
          return true;
        }
      }
      return false;
    }

    return false;
  }

  Future<RemoteReaderEntry> _selectEstkChip(
    Reader current, {
    required bool isSe1,
  }) async {
    final targetAid = isSe1 ? _estkAidSe1 : _estkAidSe0;
    final previousAid = _manager.getWorkingAid(current.id);
    try {
      await _adapter.runExclusive(() async {
        await _adapter.connect(current);
        // Bind working AID AFTER connect() so it pairs with the reader's live
        // ATR even when the card uses a standard/masked ATR without "estk".
        _manager.setWorkingAid(current.id, targetAid);
        final channel = await _manager.openSession();
        try {
          final openedAid = channel.aid?.toUpperCase();
          if (openedAid != targetAid) {
            throw StateError('estk_chip_unavailable');
          }
          String? openedEid;
          try {
            openedEid = await _manager.getEid(useChannel: channel);
          } catch (_) {}
          _recordLastOpenedChannel(
            current.id,
            aid: targetAid,
            eid: openedEid,
          );
        } finally {
          try {
            await channel.close();
          } catch (_) {}
        }
      });
    } catch (_) {
      if (previousAid != null) {
        _manager.setWorkingAid(current.id, previousAid);
      } else {
        _manager.clearWorkingAid(current.id);
      }
      _cachedProfiles = null;
      _cachedResourceInfo = null;
      _cachedWorkingAid = null;
      _profilesCachedAt = null;
      _resourceCachedAt = null;
      rethrow;
    }
    final atr = _adapter.connectedReader?.id == current.id
        ? _adapter.lastAtr
        : null;
    final atrKey = (atr != null && atr.isNotEmpty) ? atr : _noAtrFallbackKey;
    await AppSettings().setPreferredEstkAid(current.id, atrKey, targetAid);
    _cachedProfiles = null;
    _cachedResourceInfo = null;
    _cachedWorkingAid = null;
    _profilesCachedAt = null;
    _resourceCachedAt = null;
    return RemoteReaderEntry(
      id: isSe1 ? 'estk:SE1' : 'estk:SE0',
      name: isSe1 ? 'SE1 (副芯片)' : 'SE0 (主芯片)',
      selected: true,
    );
  }

  @override
  Future<List<RemoteReaderEntry>> listReaders() async {
    final readers = await _adapter.listReaders(force: true);
    String? selectedId = AppSettings().lastSelectedReader;
    if ((selectedId == null || !readers.any((r) => r.id == selectedId)) &&
        readers.isNotEmpty) {
      try {
        final current = await _selectedReader();
        selectedId = current.id;
      } catch (_) {}
    }
    final entries = readers
        .map(
          (r) => RemoteReaderEntry(
            id: r.id,
            name: r.name,
            selected: r.id == selectedId,
          ),
        )
        .toList();
    final selectedReader = selectedId == null
        ? null
        : readers.where((r) => r.id == selectedId).firstOrNull;
    if (selectedReader != null && await _detectEstkOnReader(selectedReader)) {
      final syncedAid = _syncEstkWorkingAidFromSettings(selectedReader.id);
      final connectedAid =
          (_validLastOpenedAid(selectedReader.id) ??
                  (_adapter.connectedReader?.id == selectedReader.id
                      ? _adapter.connectedReader?.aid
                      : null))
              ?.toUpperCase();
      final workingAid =
          (syncedAid ??
                  ((connectedAid == _estkAidSe0 || connectedAid == _estkAidSe1)
                      ? connectedAid
                      : null) ??
                  _estkAidSe0)
              .toUpperCase();
      entries.add(
        RemoteReaderEntry(
          id: 'estk:SE0',
          name: 'SE0 (主芯片)',
          selected: workingAid == _estkAidSe0,
        ),
      );
      entries.add(
        RemoteReaderEntry(
          id: 'estk:SE1',
          name: 'SE1 (副芯片)',
          selected: workingAid == _estkAidSe1,
        ),
      );
    }
    return entries;
  }

  @override
  Future<RemoteReaderEntry> selectReader(String selector) async {
    final normalized = selector.trim();
    if (normalized.isEmpty) throw StateError('reader_not_found');
    final lower = normalized.toLowerCase();
    if (lower == 'estk:se0' ||
        lower == 'se0' ||
        lower == 'estk:se1' ||
        lower == 'se1') {
      final current = await _selectedReader();
      if (!await _detectEstkOnReader(current)) {
        throw StateError('reader_not_found');
      }
      return _selectEstkChip(current, isSe1: lower.endsWith('se1'));
    }
    final readers = await _adapter.listReaders(force: true);
    if (readers.isEmpty) throw StateError('selected_reader_unavailable');
    Reader? matched;
    final index = int.tryParse(normalized);
    if (index != null) {
      if (index >= 1 && index <= readers.length) {
        matched = readers[index - 1];
      } else if (index == readers.length + 1 || index == readers.length + 2) {
        final current = await _selectedReader();
        if (await _detectEstkOnReader(current)) {
          return _selectEstkChip(current, isSe1: index == readers.length + 2);
        }
      }
    }
    matched ??= readers
        .where((r) => r.id.toLowerCase() == normalized.toLowerCase())
        .firstOrNull;
    matched ??= readers
        .where(
          (r) =>
              r.id.toLowerCase().contains(normalized.toLowerCase()) ||
              r.name.toLowerCase().contains(normalized.toLowerCase()),
        )
        .firstOrNull;
    if (matched == null) throw StateError('reader_not_found');
    await AppSettings().setLastSelectedReader(matched.id);
    _cachedProfiles = null;
    _cachedResourceInfo = null;
    _cachedReaderId = null;
    _cachedWorkingAid = null;
    _profilesCachedAt = null;
    _resourceCachedAt = null;
    try {
      await _networkStatus.refresh();
    } catch (_) {}
    return RemoteReaderEntry(
      id: matched.id,
      name: matched.name,
      selected: true,
    );
  }

  Future<Reader> _selectedReader() async {
    final readerId = AppSettings().lastSelectedReader;
    final readers = await _adapter.listReaders(force: true);
    if (readerId != null && readerId.isNotEmpty) {
      final matches = readers.where((reader) => reader.id == readerId).toList();
      if (matches.length == 1) return matches.single;
    }
    final sim2 = readers.where((r) => r.id.toLowerCase().contains('sim2') || r.name.toLowerCase().contains('sim 2')).toList();
    if (sim2.isNotEmpty) {
      final r = sim2.first;
      await AppSettings().setLastSelectedReader(r.id);
      return r;
    }
    if (readers.isNotEmpty) {
      final r = readers.first;
      await AppSettings().setLastSelectedReader(r.id);
      return r;
    }
    // The eUICC is briefly absent while the SIM resets after a profile switch.
    // A StateError here is not retryable, so the revert path would give up
    // immediately; a reader-unavailable AppException is classified transient.
    throw AppException(
      AppErrorCode.ERROR_OMAPI_READER_NOT_AVAILABLE,
      message: 'No reader answered; the SIM may still be resetting',
    );
  }

  Future<RemoteCardResourceInfo> _readResourceInfoOnChannel(Channel channel) async {
    String? eid;
    int? freeNvm;
    int? freeRam;
    try {
      eid = await _manager.getEid(useChannel: channel);
    } catch (_) {}
    try {
      final info2 = await _manager.getEuiccInfo2(useChannel: channel);
      freeNvm = info2.extCardResource?.freeNonVolatileMemory;
      freeRam = info2.extCardResource?.freeVolatileMemory;
    } catch (_) {}
    return RemoteCardResourceInfo(
      eid: eid,
      freeNonVolatileMemoryBytes: freeNvm,
      freeVolatileMemoryBytes: freeRam,
    );
  }

  Future<Channel> _openVerifiedSessionLocked(
    Reader reader, {
    bool allowFallbackOnUnsupported = true,
  }) async {
    final desiredAid = _syncEstkWorkingAidFromSettings(reader.id)
        ?.toUpperCase();
    final liveAtr = (_adapter.lastAtr ?? '').toUpperCase();
    final channel = await _manager.openSession();
    final openedAid = channel.aid?.toUpperCase();

    if (desiredAid != _estkAidSe1 || openedAid == _estkAidSe1) {
      return channel;
    }

    // openSession() fell back away from the selected SE1 chip (typically to
    // standard ISD-R, which exposes SE0). Never operate on SE0 while SE1 is
    // selected: probe SE1 explicitly to distinguish hot-swap from transient
    // unavailability.
    try {
      await channel.close();
    } catch (_) {}

    final outcome = await _probeEstkSe1Locked(
      reader,
      ensureConnected: false,
    );
    if (outcome == _EstkSe1ProbeOutcome.unsupported) {
      _manager.clearWorkingAid(reader.id);
      if (liveAtr.isEmpty) {
        await AppSettings().clearPreferredEstkAid(
          reader.id,
          _noAtrFallbackKey,
        );
      } else {
        await AppSettings().clearPreferredEstkAid(reader.id, liveAtr);
      }
      if (!allowFallbackOnUnsupported) {
        throw AppException(
          AppErrorCode.ERROR_ESTK_MAX_NOT_FOUND,
          message: 'Selected SE1 chip is not available on this card',
        );
      }
      return _manager.openSession();
    }
    if (outcome == _EstkSe1ProbeOutcome.supported) {
      _manager.setWorkingAid(reader.id, _estkAidSe1);
      final se1Channel = await _adapter.openChannel(
        aids: const [_estkAidSe1],
      );
      if (se1Channel.aid?.toUpperCase() != _estkAidSe1) {
        try {
          await se1Channel.close();
        } catch (_) {}
        throw AppException(
          AppErrorCode.ERROR_OMAPI_CHANNEL_OPEN_FAILED,
          message: 'Selected SE1 chip channel did not open SE1',
        );
      }
      reader.aid = _estkAidSe1;
      _adapter.updateConnectedReader(reader);
      return se1Channel;
    }
    // SE1 is still transiently unavailable: keep SE1 selected and report a
    // retryable error instead of falling back to SE0.
    _manager.setWorkingAid(reader.id, _estkAidSe1);
    throw AppException(
      AppErrorCode.ERROR_OMAPI_CHANNEL_OPEN_FAILED,
      message: 'Selected SE1 chip is temporarily unavailable',
    );
  }

  Future<List<RemoteProfileEntry>> _readProfiles(Reader reader) async {
    _syncEstkWorkingAidFromSettings(reader.id);
    return _adapter.runExclusive(() async {
      await _adapter.connect(reader);
      final channel = await _openVerifiedSessionLocked(reader);
      final liveAtr = (_adapter.lastAtr ?? '').toUpperCase();
      final openedAid = channel.aid?.toUpperCase();
      final isEstkAid =
          openedAid == _estkAidSe0 || openedAid == _estkAidSe1;
      late final List<RemoteProfileEntry> result;
      try {
        final profiles = await _manager.listProfiles(
          useChannel: channel,
          requireKnownState: true,
        );
        _cachedResourceInfo = await _readResourceInfoOnChannel(channel);
        _cachedReaderId = reader.id;
        _resourceCachedAt = DateTime.now();
        final eid = _cachedResourceInfo?.eid;
        if (openedAid != null && openedAid.isNotEmpty) {
          _recordLastOpenedChannel(reader.id, aid: openedAid, eid: eid);
        }
        if (eid != null && eid.isNotEmpty && openedAid == _estkAidSe1) {
          await AppSettings().markAsEstkMax(eid);
        }
        result = profiles.map(_toRemoteProfile).toList(growable: false);
      } finally {
        try {
          await channel.close();
        } catch (_) {}
      }
      if (!isEstkAid && liveAtr.isEmpty) {
        final savedNoAtrAid = AppSettings()
            .getPreferredEstkAid(reader.id, _noAtrFallbackKey)
            ?.toUpperCase();
        if (savedNoAtrAid == _estkAidSe0 || savedNoAtrAid == _estkAidSe1) {
          final outcome = await _probeEstkSe1Locked(
            reader,
            ensureConnected: false,
          );
          if (outcome == _EstkSe1ProbeOutcome.unsupported) {
            await AppSettings().clearPreferredEstkAid(
              reader.id,
              _noAtrFallbackKey,
            );
          }
        }
      }
      return result;
    });
  }

  RemoteProfileEntry _toRemoteProfile(EuiccProfile profile) => RemoteProfileEntry(
    iccid: profile.iccid,
    rawIccid: profile.rawIccid,
    alias: profile.displayName,
    enabled: profile.enabled,
  );

  bool _isTransientSwitchError(Object error) =>
      isTransientProfileSwitchError(error);

  /// Blocks until the eUICC answers again, or [timeout] elapses.
  ///
  /// Switching a profile resets the SIM, and the platform reports
  /// `CONNECTION_FAILED: Secure Element is not present` until the card is
  /// re-enumerated. Retrying before that only burns attempts, so this waits for
  /// the card instead of guessing a fixed delay.
  Future<bool> _waitForSecureElement(
    Reader reader, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final deadline = DateTime.now().add(timeout);
    var first = true;
    while (DateTime.now().isBefore(deadline)) {
      try {
        await _adapter.runExclusive(() async {
          // connect() short-circuits while the adapter still believes it is
          // attached, which is exactly the state a mid-transaction failure
          // leaves behind, so drop the cached session before probing.
          if (first) {
            try {
              await _adapter.disconnect();
            } catch (_) {}
          }
          await _adapter.connect(reader);
        });
        return true;
      } catch (error) {
        first = false;
        if (!_isTransientSwitchError(error)) return false;
        await Future<void>.delayed(const Duration(milliseconds: 900));
      }
    }
    return false;
  }
  static int? _slotIndex(String? readerId) {
    if (readerId == null) return null;
    final match = RegExp(r'(?:SIM|slot)[^0-9]*([1-9][0-9]*)', caseSensitive: false)
        .firstMatch(readerId);
    final slot = int.tryParse(match?.group(1) ?? '');
    return slot == null ? null : slot - 1;
  }
}
