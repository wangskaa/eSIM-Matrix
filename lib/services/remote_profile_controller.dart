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
import '../utils/error_codes.dart';
import '../utils/foreground_card_session.dart';
import '../utils/profile_tag_utils.dart';
import 'transfer_downloader.dart';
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
            final channel = await _manager.openSession();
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
        _syncEstkWorkingAidFromSettings(reader.id);
        final channel = await _manager.openSession();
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
        _syncEstkWorkingAidFromSettings(reader.id);
        final channel = await _manager.openSession();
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
        _syncEstkWorkingAidFromSettings(reader.id);
        final channel = await _manager.openSession();
        try {
          final info = await _readResourceInfoOnChannel(channel);
          _cachedResourceInfo = info;
          _cachedReaderId = reader.id;
          _cachedWorkingAid = _manager.getWorkingAid(reader.id)?.toUpperCase();
          _resourceCachedAt = DateTime.now();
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
        _syncEstkWorkingAidFromSettings(reader.id);
        final channel = await _manager.openSession();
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

  bool _hasAtrChangedForReader(String readerId) {
    if (_adapter.connectedReader?.id != readerId) return false;
    final liveAtr = (_adapter.lastAtr ?? '').toUpperCase();
    final savedAtr = (_lastOpenedAtrByReader[readerId] ?? '').toUpperCase();
    return liveAtr.isNotEmpty && savedAtr.isNotEmpty && liveAtr != savedAtr;
  }

  String? _validLastOpenedAid(String readerId) {
    final cachedAid = _lastOpenedAidByReader[readerId];
    if (cachedAid == null) return null;
    if (_hasAtrChangedForReader(readerId)) {
      _lastOpenedAidByReader.remove(readerId);
      _lastOpenedAtrByReader.remove(readerId);
      if (_cachedReaderId == readerId) {
        _cachedProfiles = null;
        _cachedResourceInfo = null;
        _cachedWorkingAid = null;
        _profilesCachedAt = null;
        _resourceCachedAt = null;
      }
      return null;
    }
    return cachedAid;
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
      if (currentWorking != persisted || lastOpened != persisted) {
        _manager.setWorkingAid(readerId, persisted);
        _lastOpenedAidByReader[readerId] = persisted;
        if (atr.isNotEmpty) {
          _lastOpenedAtrByReader[readerId] = atr;
        }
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
                (connected ? _adapter.connectedReader?.aid : null) ??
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
    // reader/ATR/EID so dual-chip ESTK MAX is still detected reliably.
    if (!ForegroundCardSession.isOpen &&
        reader.id.toLowerCase().startsWith('omapi:')) {
      final probeKey = '${reader.id}|$atr|${candidateEid ?? ''}';
      final cachedProbe = _estkSe1ProbeCache[probeKey];
      if (cachedProbe != null) return cachedProbe;
      var detected = false;
      try {
        detected = await _adapter.runExclusive(() async {
          await _adapter.connect(reader);
          final probe = await _adapter.openChannel(aids: const [_estkAidSe1]);
          try {
            return probe.aid?.toUpperCase() == _estkAidSe1;
          } finally {
            try {
              await probe.close();
            } catch (_) {}
          }
        });
      } catch (_) {
        detected = false;
      }
      _estkSe1ProbeCache[probeKey] = detected;
      if (detected && candidateEid != null && candidateEid.isNotEmpty) {
        await AppSettings().markAsEstkMax(candidateEid);
      }
      return detected;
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
          _lastOpenedAidByReader[current.id] = targetAid;
          final liveAtr = (_adapter.lastAtr ?? '').toUpperCase();
          if (liveAtr.isNotEmpty) {
            _lastOpenedAtrByReader[current.id] = liveAtr;
          }
        } finally {
          await channel.close();
        }
      });
    } catch (_) {
      _manager.setWorkingAid(current.id, previousAid ?? _estkAidSe0);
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

  Future<List<RemoteProfileEntry>> _readProfiles(Reader reader) async {
    _syncEstkWorkingAidFromSettings(reader.id);
    return _adapter.runExclusive(() async {
      await _adapter.connect(reader);
      _syncEstkWorkingAidFromSettings(reader.id);
      final channel = await _manager.openSession();
      try {
        final profiles = await _manager.listProfiles(
          useChannel: channel,
          requireKnownState: true,
        );
        _cachedResourceInfo = await _readResourceInfoOnChannel(channel);
        _cachedReaderId = reader.id;
        _resourceCachedAt = DateTime.now();
        final openedAid = channel.aid?.toUpperCase();
        if (openedAid != null && openedAid.isNotEmpty) {
          _lastOpenedAidByReader[reader.id] = openedAid;
          final liveAtr = (_adapter.lastAtr ?? '').toUpperCase();
          if (liveAtr.isNotEmpty) {
            _lastOpenedAtrByReader[reader.id] = liveAtr;
          } else {
            _lastOpenedAtrByReader.remove(reader.id);
          }
        }
        final eid = _cachedResourceInfo?.eid;
        if (eid != null &&
            eid.isNotEmpty &&
            openedAid == _estkAidSe1) {
          await AppSettings().markAsEstkMax(eid);
        }
        return profiles
            .map(_toRemoteProfile)
            .toList(growable: false);
      } finally {
        await channel.close();
      }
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
