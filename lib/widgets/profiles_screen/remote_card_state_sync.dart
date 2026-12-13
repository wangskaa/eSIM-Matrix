import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../adapter/euicc_adapter.dart';
import '../../services/remote_gateway_service.dart';

enum RemoteSyncAction {
  ignored,
  deferredBusy,
  refreshingReaders,
  missingTargetAfterRefresh,
  switchedReader,
  syncedSelectedReader,
}

/// Returns whether selecting a reader should perform a live card read instead
/// of only restoring cached profiles with a silent connect.
bool shouldLoadProfilesOnReaderSelection({
  required bool forceRefresh,
  required bool autoLoadProfiles,
  required bool hasCachedProfiles,
  required bool hasError,
  required bool isNoCard,
}) {
  if (forceRefresh) return true;
  return autoLoadProfiles && !hasCachedProfiles && !hasError && !isNoCard;
}

/// Coordinates applying remote gateway card-state changes onto the profiles UI.
///
/// When an event targets a reader not yet present in the local reader list, the
/// event is kept unhandled while refreshing the reader list and replaying once
/// the refresh finishes. If the target reader still does not exist afterward,
/// the event is closed without mutating or reloading the old selected reader.
class RemoteCardStateSyncCoordinator {
  RemoteCardStateSyncCoordinator({
    required this.readLatestEvent,
    required this.isMounted,
    required this.isAppInForeground,
    required this.isBusy,
    required this.readReaders,
    required this.readSelectedReader,
    required this.refreshReaders,
    required this.onSwitchReader,
    required this.onSyncSelectedReader,
    this.onDeferRetry,
    this.onMissingTargetAfterRefresh,
    int initialHandledVersion = 0,
    this.maxRefreshRetries = 3,
  }) : assert(maxRefreshRetries >= 1),
       _lastHandledVersion = initialHandledVersion;

  final RemoteCardStateChange Function() readLatestEvent;
  final bool Function() isMounted;
  final bool Function() isAppInForeground;
  final bool Function() isBusy;
  final List<Reader> Function() readReaders;
  final Reader? Function() readSelectedReader;
  final Future<void> Function() refreshReaders;
  final void Function(Reader reader, int index, RemoteCardStateChange event)
  onSwitchReader;
  final void Function(Reader reader, RemoteCardStateChange event)
  onSyncSelectedReader;
  final void Function()? onDeferRetry;
  final void Function(String targetReaderId, RemoteCardStateChange event)?
  onMissingTargetAfterRefresh;
  final int maxRefreshRetries;

  int _lastHandledVersion;
  int _lastRefreshedVersion = 0;
  int _refreshFailureVersion = 0;
  int _refreshFailureCount = 0;
  bool _isRefreshingReaders = false;
  Future<void>? _pendingRefresh;
  bool pendingSyncOnResume = false;

  int get lastHandledVersion => _lastHandledVersion;
  bool get isRefreshingReaders => _isRefreshingReaders;

  bool hasUnhandledEvent() => readLatestEvent().version > _lastHandledVersion;

  @visibleForTesting
  Future<void> waitForRefresh() async {
    while (_pendingRefresh != null) {
      await _pendingRefresh;
    }
  }

  RemoteSyncAction apply() {
    if (!isMounted()) return RemoteSyncAction.ignored;
    final event = readLatestEvent();
    if (event.version <= _lastHandledVersion) {
      return RemoteSyncAction.ignored;
    }
    if (isBusy() || _isRefreshingReaders) {
      pendingSyncOnResume = true;
      onDeferRetry?.call();
      return RemoteSyncAction.deferredBusy;
    }

    final targetReaderId = event.readerId;
    final selectedReader = readSelectedReader();
    if (targetReaderId != null &&
        targetReaderId.isNotEmpty &&
        selectedReader?.id != targetReaderId) {
      final readers = readReaders();
      final matchedIdx = readers.indexWhere((r) => r.id == targetReaderId);
      if (matchedIdx == -1) {
        if (_lastRefreshedVersion < event.version) {
          final retriesForVersion = _refreshFailureVersion == event.version
              ? _refreshFailureCount
              : 0;
          if (retriesForVersion < maxRefreshRetries) {
            _isRefreshingReaders = true;
            _startRefreshAndReplay(event.version);
            return RemoteSyncAction.refreshingReaders;
          }
        }
        _lastHandledVersion = event.version;
        pendingSyncOnResume = false;
        onMissingTargetAfterRefresh?.call(targetReaderId, event);
        return RemoteSyncAction.missingTargetAfterRefresh;
      }

      _lastHandledVersion = event.version;
      pendingSyncOnResume = false;
      onSwitchReader(readers[matchedIdx], matchedIdx, event);
      return RemoteSyncAction.switchedReader;
    }

    _lastHandledVersion = event.version;
    pendingSyncOnResume = false;
    if (selectedReader != null) {
      onSyncSelectedReader(selectedReader, event);
    }
    return RemoteSyncAction.syncedSelectedReader;
  }

  void _startRefreshAndReplay(int eventVersion) {
    late final Future<void> task;
    task = _refreshAndReplay(eventVersion).whenComplete(() {
      if (identical(_pendingRefresh, task)) {
        _pendingRefresh = null;
      }
    });
    _pendingRefresh = task;
    unawaited(task);
  }

  Future<void> _refreshAndReplay(int eventVersion) async {
    var refreshFailed = false;
    try {
      await refreshReaders();
    } catch (_) {
      refreshFailed = true;
    } finally {
      _isRefreshingReaders = false;
    }
    if (!refreshFailed) {
      if (eventVersion > _lastRefreshedVersion) {
        _lastRefreshedVersion = eventVersion;
      }
      if (_refreshFailureVersion == eventVersion) {
        _refreshFailureCount = 0;
      }
    } else {
      if (_refreshFailureVersion == eventVersion) {
        _refreshFailureCount++;
      } else {
        _refreshFailureVersion = eventVersion;
        _refreshFailureCount = 1;
      }
    }
    if (!isMounted()) return;
    if (!isAppInForeground()) {
      pendingSyncOnResume = true;
      return;
    }
    if (refreshFailed) {
      if (_refreshFailureCount < maxRefreshRetries) {
        pendingSyncOnResume = true;
        onDeferRetry?.call();
        return;
      }
      // Failure budget exhausted: replay so apply() closes the event cleanly
      // without mutating the previously selected reader (or handles a newer
      // event if one arrived in the meantime).
      apply();
      return;
    }
    apply();
  }
}
