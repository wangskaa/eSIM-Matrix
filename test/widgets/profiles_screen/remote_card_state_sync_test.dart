import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:nlpa2/adapter/euicc_adapter.dart';
import 'package:nlpa2/services/remote_gateway_service.dart';
import 'package:nlpa2/widgets/profiles_screen/remote_card_state_sync.dart';

const String _estkAidSe1 = 'A06573746B6D65FFFF4953442D522031';

void main() {
  final adapter = _FakeAdapter();

  test(
    'refreshes reader list and replays event when remote reader is missing without touching old reader',
    () async {
      final sim1 = Reader(id: 'omapi:SIM1', name: 'SIM 1', source: adapter);
      final sim2 = Reader(id: 'omapi:SIM2', name: 'SIM 2', source: adapter);
      var readers = <Reader>[sim1];
      Reader? selectedReader = sim1;
      const latestEvent = RemoteCardStateChange(
        version: 1,
        readerId: 'omapi:SIM2',
        estkAid: _estkAidSe1,
      );

      final refreshGate = Completer<void>();
      var refreshCalls = 0;
      final switchedEvents = <(Reader, int, RemoteCardStateChange)>[];
      final syncedSelectedEvents = <(Reader, RemoteCardStateChange)>[];

      final coordinator = RemoteCardStateSyncCoordinator(
        readLatestEvent: () => latestEvent,
        isMounted: () => true,
        isAppInForeground: () => true,
        isBusy: () => false,
        readReaders: () => readers,
        readSelectedReader: () => selectedReader,
        refreshReaders: () async {
          refreshCalls++;
          await refreshGate.future;
          readers = [sim1, sim2];
        },
        onSwitchReader: (reader, index, event) {
          switchedEvents.add((reader, index, event));
          selectedReader = reader;
        },
        onSyncSelectedReader: (reader, event) {
          syncedSelectedEvents.add((reader, event));
        },
      );

      final firstAction = coordinator.apply();
      expect(firstAction, RemoteSyncAction.refreshingReaders);
      expect(refreshCalls, 1);
      // Event must NOT be marked handled before refresh + replay completes.
      expect(coordinator.lastHandledVersion, 0);
      expect(coordinator.hasUnhandledEvent(), isTrue);
      // Old selected reader (SIM1) must NOT be reloaded or bound with SIM2's AID.
      expect(syncedSelectedEvents, isEmpty);
      expect(switchedEvents, isEmpty);
      expect(sim1.isEstkMax, isFalse);

      // Complete refresh with SIM2 now discovered -> automatically replays event.
      refreshGate.complete();
      await coordinator.waitForRefresh();

      expect(refreshCalls, 1);
      expect(coordinator.lastHandledVersion, 1);
      expect(coordinator.hasUnhandledEvent(), isFalse);
      expect(syncedSelectedEvents, isEmpty);
      expect(switchedEvents, hasLength(1));
      expect(switchedEvents.single.$1.id, 'omapi:SIM2');
      expect(switchedEvents.single.$2, 1);
      expect(switchedEvents.single.$3.estkAid, _estkAidSe1);
    },
  );

  test(
    'does not bind AID or listProfiles on old reader when target reader stays missing after refresh',
    () async {
      final sim1 = Reader(id: 'omapi:SIM1', name: 'SIM 1', source: adapter);
      final readers = <Reader>[sim1];
      final Reader selectedReader = sim1;
      const latestEvent = RemoteCardStateChange(
        version: 2,
        readerId: 'usb:removed-reader',
        estkAid: _estkAidSe1,
      );

      var refreshCalls = 0;
      var switchCalls = 0;
      var syncSelectedCalls = 0;
      final missingTargets = <String>[];

      final coordinator = RemoteCardStateSyncCoordinator(
        readLatestEvent: () => latestEvent,
        isMounted: () => true,
        isAppInForeground: () => true,
        isBusy: () => false,
        readReaders: () => readers,
        readSelectedReader: () => selectedReader,
        refreshReaders: () async {
          refreshCalls++;
        },
        onSwitchReader: (_, _, _) => switchCalls++,
        onSyncSelectedReader: (_, _) => syncSelectedCalls++,
        onMissingTargetAfterRefresh: (targetId, _) {
          missingTargets.add(targetId);
        },
      );

      expect(coordinator.apply(), RemoteSyncAction.refreshingReaders);
      await coordinator.waitForRefresh();

      // Refreshed once, did not loop infinitely, marked handled, and never touched SIM1.
      expect(refreshCalls, 1);
      expect(switchCalls, 0);
      expect(syncSelectedCalls, 0);
      expect(missingTargets, ['usb:removed-reader']);
      expect(coordinator.lastHandledVersion, 2);
      expect(coordinator.apply(), RemoteSyncAction.ignored);
    },
  );

  test(
    'syncs newly selected target reader when refresh itself selects the target',
    () async {
      final sim2 = Reader(id: 'omapi:SIM2', name: 'SIM 2', source: adapter);
      var readers = <Reader>[];
      Reader? selectedReader;
      const latestEvent = RemoteCardStateChange(
        version: 3,
        readerId: 'omapi:SIM2',
        estkAid: _estkAidSe1,
      );

      final synced = <(Reader, RemoteCardStateChange)>[];

      final coordinator = RemoteCardStateSyncCoordinator(
        readLatestEvent: () => latestEvent,
        isMounted: () => true,
        isAppInForeground: () => true,
        isBusy: () => false,
        readReaders: () => readers,
        readSelectedReader: () => selectedReader,
        refreshReaders: () async {
          readers = [sim2];
          selectedReader = sim2;
        },
        onSwitchReader: (_, _, _) => fail('should sync already selected target'),
        onSyncSelectedReader: (reader, event) {
          synced.add((reader, event));
        },
      );

      expect(coordinator.apply(), RemoteSyncAction.refreshingReaders);
      await coordinator.waitForRefresh();

      expect(coordinator.lastHandledVersion, 3);
      expect(synced, hasLength(1));
      expect(synced.single.$1.id, 'omapi:SIM2');
      expect(synced.single.$2.estkAid, _estkAidSe1);
    },
  );

  test(
    'defers overlapping events while refreshing and replays the latest version afterward',
    () async {
      final sim1 = Reader(id: 'omapi:SIM1', name: 'SIM 1', source: adapter);
      final sim2 = Reader(id: 'omapi:SIM2', name: 'SIM 2', source: adapter);
      final sim3 = Reader(id: 'omapi:SIM3', name: 'SIM 3', source: adapter);
      var readers = <Reader>[sim1];
      Reader? selectedReader = sim1;
      var latestEvent = const RemoteCardStateChange(
        version: 4,
        readerId: 'omapi:SIM2',
      );

      final firstRefreshGate = Completer<void>();
      var refreshCalls = 0;
      var deferCalls = 0;
      final switchedIds = <String>[];

      final coordinator = RemoteCardStateSyncCoordinator(
        readLatestEvent: () => latestEvent,
        isMounted: () => true,
        isAppInForeground: () => true,
        isBusy: () => false,
        readReaders: () => readers,
        readSelectedReader: () => selectedReader,
        refreshReaders: () async {
          refreshCalls++;
          if (refreshCalls == 1) {
            await firstRefreshGate.future;
            readers = [sim1, sim2];
          } else {
            readers = [sim1, sim2, sim3];
          }
        },
        onSwitchReader: (reader, _, _) {
          switchedIds.add(reader.id);
          selectedReader = reader;
        },
        onSyncSelectedReader: (_, _) {},
        onDeferRetry: () => deferCalls++,
      );

      expect(coordinator.apply(), RemoteSyncAction.refreshingReaders);

      // A newer event targeting SIM3 arrives while SIM2's refresh is still in flight.
      latestEvent = const RemoteCardStateChange(
        version: 5,
        readerId: 'omapi:SIM3',
        estkAid: _estkAidSe1,
      );
      expect(coordinator.apply(), RemoteSyncAction.deferredBusy);
      expect(deferCalls, 1);
      expect(refreshCalls, 1);

      firstRefreshGate.complete();
      await coordinator.waitForRefresh();

      // Replay saw version 5, refreshed once more for SIM3, and switched cleanly to SIM3.
      expect(refreshCalls, 2);
      expect(switchedIds, ['omapi:SIM3']);
      expect(coordinator.lastHandledVersion, 5);
    },
  );

  test(
    'keeps event unhandled for resume when app backgrounds during reader refresh',
    () async {
      final sim1 = Reader(id: 'omapi:SIM1', name: 'SIM 1', source: adapter);
      final sim2 = Reader(id: 'omapi:SIM2', name: 'SIM 2', source: adapter);
      var readers = <Reader>[sim1];
      Reader? selectedReader = sim1;
      var inForeground = true;
      const latestEvent = RemoteCardStateChange(
        version: 6,
        readerId: 'omapi:SIM2',
        estkAid: _estkAidSe1,
      );

      final refreshGate = Completer<void>();
      final switchedIds = <String>[];

      final coordinator = RemoteCardStateSyncCoordinator(
        readLatestEvent: () => latestEvent,
        isMounted: () => true,
        isAppInForeground: () => inForeground,
        isBusy: () => false,
        readReaders: () => readers,
        readSelectedReader: () => selectedReader,
        refreshReaders: () async {
          await refreshGate.future;
          readers = [sim1, sim2];
        },
        onSwitchReader: (reader, _, _) {
          switchedIds.add(reader.id);
          selectedReader = reader;
        },
        onSyncSelectedReader: (_, _) {},
      );

      expect(coordinator.apply(), RemoteSyncAction.refreshingReaders);
      inForeground = false;
      refreshGate.complete();
      await coordinator.waitForRefresh();

      expect(coordinator.lastHandledVersion, 0);
      expect(coordinator.pendingSyncOnResume, isTrue);
      expect(switchedIds, isEmpty);

      inForeground = true;
      expect(coordinator.apply(), RemoteSyncAction.switchedReader);
      expect(coordinator.lastHandledVersion, 6);
      expect(coordinator.pendingSyncOnResume, isFalse);
      expect(switchedIds, ['omapi:SIM2']);
    },
  );

  test(
    'preserves retry opportunity when reader refresh throws transiently and recovers on retry',
    () async {
      final sim1 = Reader(id: 'omapi:SIM1', name: 'SIM 1', source: adapter);
      final sim2 = Reader(id: 'omapi:SIM2', name: 'SIM 2', source: adapter);
      var readers = <Reader>[sim1];
      Reader? selectedReader = sim1;
      const latestEvent = RemoteCardStateChange(
        version: 7,
        readerId: 'omapi:SIM2',
        estkAid: _estkAidSe1,
      );

      var refreshCalls = 0;
      var deferCalls = 0;
      final switchedEvents = <(Reader, int, RemoteCardStateChange)>[];
      final syncedSelectedEvents = <(Reader, RemoteCardStateChange)>[];

      final coordinator = RemoteCardStateSyncCoordinator(
        readLatestEvent: () => latestEvent,
        isMounted: () => true,
        isAppInForeground: () => true,
        isBusy: () => false,
        readReaders: () => readers,
        readSelectedReader: () => selectedReader,
        refreshReaders: () async {
          refreshCalls++;
          if (refreshCalls == 1) {
            throw StateError('transient_reader_list_error');
          }
          readers = [sim1, sim2];
        },
        onSwitchReader: (reader, index, event) {
          switchedEvents.add((reader, index, event));
          selectedReader = reader;
        },
        onSyncSelectedReader: (reader, event) {
          syncedSelectedEvents.add((reader, event));
        },
        onDeferRetry: () => deferCalls++,
      );

      // First attempt fails transiently -> must keep event unhandled and schedule retry.
      expect(coordinator.apply(), RemoteSyncAction.refreshingReaders);
      await coordinator.waitForRefresh();

      expect(refreshCalls, 1);
      expect(deferCalls, 1);
      expect(coordinator.lastHandledVersion, 0);
      expect(coordinator.hasUnhandledEvent(), isTrue);
      expect(coordinator.pendingSyncOnResume, isTrue);
      expect(switchedEvents, isEmpty);
      expect(syncedSelectedEvents, isEmpty);

      // Scheduled retry re-runs refreshReaders, discovers SIM2, and completes sync.
      expect(coordinator.apply(), RemoteSyncAction.refreshingReaders);
      await coordinator.waitForRefresh();

      expect(refreshCalls, 2);
      expect(coordinator.lastHandledVersion, 7);
      expect(coordinator.hasUnhandledEvent(), isFalse);
      expect(coordinator.pendingSyncOnResume, isFalse);
      expect(syncedSelectedEvents, isEmpty);
      expect(switchedEvents, hasLength(1));
      expect(switchedEvents.single.$1.id, 'omapi:SIM2');
      expect(switchedEvents.single.$2, 1);
      expect(switchedEvents.single.$3.estkAid, _estkAidSe1);
    },
  );

  test(
    'stops retrying after maxRefreshRetries consecutive refresh failures without touching old reader',
    () async {
      final sim1 = Reader(id: 'omapi:SIM1', name: 'SIM 1', source: adapter);
      final readers = <Reader>[sim1];
      final Reader selectedReader = sim1;
      const latestEvent = RemoteCardStateChange(
        version: 8,
        readerId: 'omapi:SIM2',
        estkAid: _estkAidSe1,
      );

      var refreshCalls = 0;
      var deferCalls = 0;
      var switchCalls = 0;
      var syncSelectedCalls = 0;
      final missingTargets = <String>[];

      final coordinator = RemoteCardStateSyncCoordinator(
        readLatestEvent: () => latestEvent,
        isMounted: () => true,
        isAppInForeground: () => true,
        isBusy: () => false,
        readReaders: () => readers,
        readSelectedReader: () => selectedReader,
        refreshReaders: () async {
          refreshCalls++;
          throw StateError('persistent_reader_list_error');
        },
        onSwitchReader: (_, _, _) => switchCalls++,
        onSyncSelectedReader: (_, _) => syncSelectedCalls++,
        onDeferRetry: () => deferCalls++,
        onMissingTargetAfterRefresh: (targetId, _) {
          missingTargets.add(targetId);
        },
        maxRefreshRetries: 2,
      );

      // Attempt 1 fails -> schedules retry.
      expect(coordinator.apply(), RemoteSyncAction.refreshingReaders);
      await coordinator.waitForRefresh();
      expect(refreshCalls, 1);
      expect(deferCalls, 1);
      expect(coordinator.lastHandledVersion, 0);

      // Attempt 2 fails -> exhausts budget and closes event without touching SIM1.
      expect(coordinator.apply(), RemoteSyncAction.refreshingReaders);
      await coordinator.waitForRefresh();
      expect(refreshCalls, 2);
      expect(deferCalls, 1);
      expect(switchCalls, 0);
      expect(syncSelectedCalls, 0);
      expect(missingTargets, ['omapi:SIM2']);
      expect(coordinator.lastHandledVersion, 8);
      expect(coordinator.pendingSyncOnResume, isFalse);
      expect(coordinator.apply(), RemoteSyncAction.ignored);
    },
  );

  test(
    'shouldLoadProfilesOnReaderSelection forces refresh on remote switch even with cached profiles',
    () {
      expect(
        shouldLoadProfilesOnReaderSelection(
          forceRefresh: true,
          autoLoadProfiles: true,
          hasCachedProfiles: true,
          hasError: false,
          isNoCard: false,
        ),
        isTrue,
      );
      expect(
        shouldLoadProfilesOnReaderSelection(
          forceRefresh: true,
          autoLoadProfiles: false,
          hasCachedProfiles: true,
          hasError: true,
          isNoCard: true,
        ),
        isTrue,
      );
      expect(
        shouldLoadProfilesOnReaderSelection(
          forceRefresh: false,
          autoLoadProfiles: true,
          hasCachedProfiles: true,
          hasError: false,
          isNoCard: false,
        ),
        isFalse,
      );
      expect(
        shouldLoadProfilesOnReaderSelection(
          forceRefresh: false,
          autoLoadProfiles: true,
          hasCachedProfiles: false,
          hasError: false,
          isNoCard: false,
        ),
        isTrue,
      );
    },
  );
}

class _FakeAdapter extends Fake implements Adapter {}
