import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';
import 'package:nlpa2/adapter/euicc_adapter.dart';
import 'package:nlpa2/models/asn1/rsp_definitions.g.dart';
import 'package:nlpa2/services/remote_gateway_service.dart';
import 'package:nlpa2/services/remote_profile_controller.dart';
import 'package:nlpa2/services/sms_relay_service.dart';
import 'package:nlpa2/settings/app_settings.dart';
import 'package:nlpa2/utils/hex_utils.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _estkAtr = '3B9F96801FC78031E073FE211B6573746B6D6520900075';
const _nonEstkAtr = '3B9F96801FC78031E073FE211B66746B6D6500900000';
const _estkAidSe0 = 'A06573746B6D65FFFF4953442D522030';
const _estkAidSe1 = 'A06573746B6D65FFFF4953442D522031';
const _standardIsdrAid = 'A0000005591010FFFFFFFF8900000100';

const _eidSe0 = '89049032000001000000000000000001';
const _eidSe1 = '89049032000001000000000000000002';
const _eidSim1 = '89049032000001000000000000000099';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Telegram ESTKme MAX dual-chip (SE0 <-> SE1) switching', () {
    const chatId = '10000001';

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await AppSettings().init();
    });

    test(
      'cold-start /readers detects ESTK MAX and inline buttons switch SE0 <-> SE1',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // 1. Send /readers as the very first Telegram command (before /list).
        final readersPayload = await service.handleTelegramUpdateForTesting({
          'update_id': 1,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/readers',
          },
        }, chatId);

        expect(readersPayload, isNotNull);
        final readersText = '${readersPayload!['text']}';
        expect(readersText, contains('SE0 (主芯片)'));
        expect(readersText, contains('SE1 (副芯片)'));

        final markup =
            readersPayload['reply_markup'] as Map<String, Object?>;
        final keyboard = markup['inline_keyboard'] as List;
        final callbacks = keyboard
            .expand((row) => row as List)
            .map((btn) => '${(btn as Map)['callback_data']}')
            .toList();
        expect(callbacks, contains('reader:estk:SE1'));

        // 2. Click the generated Telegram inline button to switch to SE1.
        final switchSe1Payload = await service.handleTelegramUpdateForTesting({
          'update_id': 2,
          'callback_query': {
            'id': 'cb_se1',
            'from': {'id': 10000001, 'is_bot': false},
            'message': {
              'chat': {'id': 10000001, 'type': 'private'},
            },
            'data': 'reader:estk:SE1',
          },
        }, chatId);

        expect(switchSe1Payload, isNotNull);
        final se1ListText = '${switchSe1Payload!['text']}';
        expect(se1ListText, contains('已切换当前活动读卡器为：【SE1 (副芯片)】'));
        expect(se1ListText, contains('SE1 Secondary HK'));
        expect(se1ListText, isNot(contains('SE0 Primary UK')));
        expect(se1ListText, contains(_eidSe1));

        // 3. Re-check /readers: SE1 must be marked active and SE0 button offered.
        final readersAfterSe1 = await service.handleTelegramUpdateForTesting({
          'update_id': 3,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/readers',
          },
        }, chatId);
        final afterSe1Text = '${readersAfterSe1!['text']}';
        expect(
          afterSe1Text,
          contains('🟢 [当前选中] SE1 (副芯片)'),
        );

        // 4. Switch back to SE0 via numeric index (`/reader 2`, matching [2] estk:SE0).
        final switchSe0Payload = await service.handleTelegramUpdateForTesting({
          'update_id': 4,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/reader 2',
          },
        }, chatId);
        final se0ListText = '${switchSe0Payload!['text']}';
        expect(se0ListText, contains('已切换当前活动读卡器为：【SE0 (主芯片)】'));
        expect(se0ListText, contains('SE0 Primary UK'));
        expect(se0ListText, contains(_eidSe0));
      },
    );

    test(
      'dual-SIM phone (SIM1 standard + SIM2 ESTK MAX) switches physical slots and chips cleanly',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.standardSim1(),
            'omapi:SIM2': _FakeSlotCard.estkMax(),
          },
        );
        await AppSettings().setLastSelectedReader('omapi:SIM1');

        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // On SIM1 (non-ESTK), /readers should NOT show ESTK SE0/SE1.
        final sim1Readers = await service.handleTelegramUpdateForTesting({
          'update_id': 10,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/readers',
          },
        }, chatId);
        expect('${sim1Readers!['text']}', isNot(contains('estk:SE0')));
        expect('${sim1Readers['text']}', isNot(contains('SE0 (主芯片)')));

        // Switch to SIM2 via button `reader:2`.
        await service.handleTelegramUpdateForTesting({
          'update_id': 11,
          'callback_query': {
            'id': 'cb_sim2',
            'from': {'id': 10000001, 'is_bot': false},
            'message': {
              'chat': {'id': 10000001, 'type': 'private'},
            },
            'data': 'reader:2',
          },
        }, chatId);

        // Now /readers on SIM2 must detect ESTK MAX and offer SE1 button.
        final sim2Readers = await service.handleTelegramUpdateForTesting({
          'update_id': 12,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/readers',
          },
        }, chatId);
        expect('${sim2Readers!['text']}', contains('SE0 (主芯片)'));
        expect('${sim2Readers['text']}', contains('SE1 (副芯片)'));

        // Switch to SE1 via button `reader:estk:SE1` and verify SE1 profiles load.
        final se1Reply = await service.handleTelegramUpdateForTesting({
          'update_id': 13,
          'callback_query': {
            'id': 'cb_sim2_se1',
            'from': {'id': 10000001, 'is_bot': false},
            'message': {
              'chat': {'id': 10000001, 'type': 'private'},
            },
            'data': 'reader:estk:SE1',
          },
        }, chatId);
        expect('${se1Reply!['text']}', contains('SE1 Secondary HK'));
        expect('${se1Reply['text']}', contains(_eidSe1));
      },
    );

    test(
      'syncs App UI preferred ESTK chip with Telegram /readers and /list',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(),
          },
        );
        // Simulate App UI having switched this ESTK MAX card to SE1.
        await AppSettings().setPreferredEstkAid(
          'omapi:SIM1',
          _estkAtr,
          _estkAidSe1,
        );

        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // /readers reflects SE1 saved by App UI.
        final readersReply = await service.handleTelegramUpdateForTesting({
          'update_id': 20,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/readers',
          },
        }, chatId);
        expect(
          '${readersReply!['text']}',
          contains('🟢 [当前选中] SE1 (副芯片)'),
        );

        // /list reads SE1 profiles directly.
        final listReply = await service.handleTelegramUpdateForTesting({
          'update_id': 21,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/list',
          },
        }, chatId);
        expect('${listReply!['text']}', contains('SE1 Secondary HK'));

        // Clicking SE0 button in Telegram switches back to SE0 and updates AppSettings.
        final se0Reply = await service.handleTelegramUpdateForTesting({
          'update_id': 22,
          'callback_query': {
            'id': 'cb_sync_se0',
            'from': {'id': 10000001, 'is_bot': false},
            'message': {
              'chat': {'id': 10000001, 'type': 'private'},
            },
            'data': 'reader:estk:SE0',
          },
        }, chatId);
        expect('${se0Reply!['text']}', contains('SE0 Primary UK'));
        expect('${se0Reply['text']}', contains(_eidSe0));
        expect(
          AppSettings().getPreferredEstkAid('omapi:SIM1', _estkAtr),
          equals(_estkAidSe0),
        );
      },
    );

    test(
      'rejects estk:SE1 selection when current slot is a non-ESTK card',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.standardSim1(),
          },
        );
        await AppSettings().setLastSelectedReader('omapi:SIM1');

        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        await expectLater(
          service.selectReader('estk:SE1'),
          throwsA(
            isA<RemoteGatewayException>().having(
              (e) => e.code,
              'code',
              'reader_not_found',
            ),
          ),
        );
        expect(
          AppSettings().getPreferredEstkAid('omapi:SIM1', _nonEstkAtr),
          isNull,
        );
      },
    );

    test(
      'detects and switches ESTK MAX when OMAPI hides ATR after recognition',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(exposeAtr: false),
          },
        );
        await AppSettings().markAsEstkMax(_eidSe0);

        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // Initial /list reads SE0 and caches the recognized ESTK EID.
        final initialList = await service.handleTelegramUpdateForTesting({
          'update_id': 30,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/list',
          },
        }, chatId);
        expect('${initialList!['text']}', contains('SE0 Primary UK'));

        // Simulate disconnected OMAPI session before /readers.
        await adapter.disconnect();

        final readersReply = await service.handleTelegramUpdateForTesting({
          'update_id': 31,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/readers',
          },
        }, chatId);
        expect('${readersReply!['text']}', contains('SE0 (主芯片)'));
        expect('${readersReply['text']}', contains('SE1 (副芯片)'));

        final se1Reply = await service.handleTelegramUpdateForTesting({
          'update_id': 32,
          'callback_query': {
            'id': 'cb_no_atr_se1',
            'from': {'id': 10000001, 'is_bot': false},
            'message': {
              'chat': {'id': 10000001, 'type': 'private'},
            },
            'data': 'reader:estk:SE1',
          },
        }, chatId);
        expect('${se1Reply!['text']}', contains('SE1 Secondary HK'));
        expect('${se1Reply['text']}', contains(_eidSe1));
      },
    );

    test(
      '/list shows active ESTK chip and offers one-click SE0 <-> SE1 switch button',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        final listSe0 = await service.handleTelegramUpdateForTesting({
          'update_id': 40,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/list',
          },
        }, chatId);
        expect('${listSe0!['text']}', contains('SE0 (主芯片)'));
        final se0Callbacks = ((listSe0['reply_markup'] as Map)['inline_keyboard'] as List)
            .expand((row) => row as List)
            .map((btn) => '${(btn as Map)['callback_data']}')
            .toList();
        expect(se0Callbacks, contains('reader:estk:SE1'));

        final listSe1 = await service.handleTelegramUpdateForTesting({
          'update_id': 41,
          'callback_query': {
            'id': 'cb_list_se1',
            'from': {'id': 10000001, 'is_bot': false},
            'message': {
              'chat': {'id': 10000001, 'type': 'private'},
            },
            'data': 'reader:estk:SE1',
          },
        }, chatId);
        expect('${listSe1!['text']}', contains('SE1 (副芯片)'));
        final se1Callbacks = ((listSe1['reply_markup'] as Map)['inline_keyboard'] as List)
            .expand((row) => row as List)
            .map((btn) => '${(btn as Map)['callback_data']}')
            .toList();
        expect(se1Callbacks, contains('reader:estk:SE0'));

        final statusSe1 = await service.handleTelegramUpdateForTesting({
          'update_id': 42,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/status',
          },
        }, chatId);
        expect('${statusSe1!['text']}', contains('omapi:SIM1 · SE1 (副芯片)'));
      },
    );

    test(
      'single-chip ESTK card rejects SE1 switch without polluting AppSettings',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.singleChipEstk(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        final failReply = await service.handleTelegramUpdateForTesting({
          'update_id': 50,
          'callback_query': {
            'id': 'cb_single_se1',
            'from': {'id': 10000001, 'is_bot': false},
            'message': {
              'chat': {'id': 10000001, 'type': 'private'},
            },
            'data': 'reader:estk:SE1',
          },
        }, chatId);
        expect('${failReply!['text']}', contains('当前卡片不支持切换到目标芯片'));
        expect(
          AppSettings().getPreferredEstkAid('omapi:SIM1', _estkAtr),
          isNull,
        );
        expect(AppSettings().isEstkMax(_eidSe0), isFalse);

        final listReply = await service.handleTelegramUpdateForTesting({
          'update_id': 51,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/list',
          },
        }, chatId);
        expect('${listReply!['text']}', contains('SE0 Primary UK'));
      },
    );

    test(
      'switching profiles on SE1 after setting SE0 default supports cross-chip revert back to SE0',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMaxWithTwoSe1Profiles(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // 1. Set SE0 card as default.
        await service.setDefaultProfile();

        // 2. Switch to SE1, where SE1 Secondary HK is enabled and SE1 Backup JP is disabled.
        await service.selectReader('estk:SE1');

        // 3. Switch to SE1 Backup JP (default rollback stays on SE0 Primary UK).
        final switchRes = await service.switchProfile(
          'SE1 Backup JP',
          duration: const Duration(minutes: 5),
        );
        expect(switchRes['state'], equals('waiting_for_service'));

        // 4. Revert must automatically switch back to SE0 and restore SE0 Primary UK.
        final revertRes = await service.revertProfile();
        expect(revertRes['state'], equals('reverted'));
        expect(revertRes['profile'], equals('SE0 Primary UK'));

        final listAfterRevert = await service.handleTelegramUpdateForTesting({
          'update_id': 55,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/list',
          },
        }, chatId);
        expect('${listAfterRevert!['text']}', contains('SE0 (主芯片)'));
        expect('${listAfterRevert['text']}', contains('SE0 Primary UK'));
        expect('${listAfterRevert['text']}', contains(_eidSe0));
      },
    );

    test(
      'detects and switches ESTK MAX when OMAPI reports a standard/masked ATR without estk signature',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(atrOverride: _nonEstkAtr),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // Cold-start /readers with no prior AppSettings recognition must still
        // detect ESTK MAX by probing SE1 AID directly.
        final readersReply = await service.handleTelegramUpdateForTesting({
          'update_id': 60,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/readers',
          },
        }, chatId);
        expect('${readersReply!['text']}', contains('SE0 (主芯片)'));
        expect('${readersReply['text']}', contains('SE1 (副芯片)'));

        // Switch to SE1 even with a masked/standard ATR.
        final se1Reply = await service.handleTelegramUpdateForTesting({
          'update_id': 61,
          'callback_query': {
            'id': 'cb_masked_se1',
            'from': {'id': 10000001, 'is_bot': false},
            'message': {
              'chat': {'id': 10000001, 'type': 'private'},
            },
            'data': 'reader:estk:SE1',
          },
        }, chatId);
        expect('${se1Reply!['text']}', contains('SE1 (副芯片)'));
        expect('${se1Reply['text']}', contains('SE1 Secondary HK'));
        expect('${se1Reply['text']}', contains(_eidSe1));

        // Switch back to SE0 via one-click /list button.
        final se0Reply = await service.handleTelegramUpdateForTesting({
          'update_id': 62,
          'callback_query': {
            'id': 'cb_masked_se0',
            'from': {'id': 10000001, 'is_bot': false},
            'message': {
              'chat': {'id': 10000001, 'type': 'private'},
            },
            'data': 'reader:estk:SE0',
          },
        }, chatId);
        expect('${se0Reply!['text']}', contains('SE0 (主芯片)'));
        expect('${se0Reply['text']}', contains('SE0 Primary UK'));
        expect('${se0Reply['text']}', contains(_eidSe0));
      },
    );

    test(
      'supports cross-chip 5-min temporary switch on 0-active SE1 and permanent enable without default',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMaxWithDisabledSe1(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // Case A: Without any default set, temporary switch on 0-active SE1 guides user cleanly.
        await service.selectReader('estk:SE1');
        final tempNoDefault = await service.handleTelegramUpdateForTesting({
          'update_id': 70,
          'callback_query': {
            'id': 'cb_temp_zero_nodef',
            'from': {'id': 10000001, 'is_bot': false},
            'message': {
              'chat': {'id': 10000001, 'type': 'private'},
            },
            'data': 'use_temp:1',
          },
        }, chatId);
        expect('${tempNoDefault!['text']}', contains('当前芯片暂无已激活的卡'));

        // Case B: Set default on SE0, switch to 0-active SE1, 5-min temporary switch succeeds cross-chip!
        await service.selectReader('estk:SE0');
        await service.setDefaultProfile();
        await service.selectReader('estk:SE1');

        final beforeVer = service.cardStateChange.value.version;
        final tempCrossChip = await service.handleTelegramUpdateForTesting({
          'update_id': 71,
          'callback_query': {
            'id': 'cb_temp_cross_chip',
            'from': {'id': 10000001, 'is_bot': false},
            'message': {
              'chat': {'id': 10000001, 'type': 'private'},
            },
            'data': 'use_temp:1',
          },
        }, chatId);
        expect(
          '${tempCrossChip!['text']}',
          contains('正在临时切换至：【SE1 Secondary HK】'),
        );
        expect(service.cardStateChange.value.version, greaterThan(beforeVer));
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe1));

        final revertRes = await service.revertProfile();
        expect(revertRes['state'], equals('reverted'));
        expect(revertRes['profile'], equals('SE0 Primary UK'));
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe0));
      },
    );

    test(
      '/list uses compact 2-button Layout B rows without inline delete buttons',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMaxWithDisabledSe1(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        final se1Reply = await service.handleTelegramUpdateForTesting({
          'update_id': 80,
          'callback_query': {
            'id': 'cb_wide_btn',
            'from': {'id': 10000001, 'is_bot': false},
            'message': {
              'chat': {'id': 10000001, 'type': 'private'},
            },
            'data': 'reader:estk:SE1',
          },
        }, chatId);
        final keyboard =
            ((se1Reply!['reply_markup'] as Map)['inline_keyboard'] as List);
        final enableRow = keyboard.firstWhere(
          (row) => (row as List).any(
            (btn) => '${(btn as Map)['callback_data']}' == 'use:1',
          ),
        ) as List;
        // Layout B: 2 wide buttons per row ([🔄 #1 <name>] | [⏱️ 5分接码 #1]), no inline delete.
        expect(enableRow.length, equals(2));
        expect(
          '${(enableRow[0] as Map)['text']}',
          equals('🔄 #1 SE1 Secondary HK'),
        );
        expect(
          '${(enableRow[1] as Map)['callback_data']}',
          equals('use_temp:1'),
        );
        final allCallbacks = keyboard
            .expand((row) => row as List)
            .map((btn) => '${(btn as Map)['callback_data']}')
            .toList();
        expect(allCallbacks.where((cb) => cb.startsWith('del:')), isEmpty);
      },
    );

    test(
      'supports cross-chip KeepAlive on SE1 while running on SE0 and reverts to SE0',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMaxWithDisabledSe1(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // 1. Set SE0 card as default.
        await service.setDefaultProfile();

        // 2. Switch to SE1 and register a 90-day keep-alive rule on SE1 Secondary HK.
        await service.selectReader('estk:SE1');
        final setRes = await service.setKeepAliveRule(
          'SE1 Secondary HK',
          intervalDays: 90,
        );
        final se1Iccid = '${setRes['iccid']}';

        // 3. Switch back to SE0 for daily usage.
        await service.selectReader('estk:SE0');

        // /keepalive on SE0 shows the SE1 rule and offers one-click SE1 switch.
        final kaReply = await service.handleTelegramUpdateForTesting({
          'update_id': 90,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/keepalive',
          },
        }, chatId);
        expect('${kaReply!['text']}', contains('SE1 Secondary HK'));
        expect('${kaReply['text']}', contains('SE1 副芯片'));
        final kaCallbacks = ((kaReply['reply_markup'] as Map)['inline_keyboard'] as List)
            .expand((row) => row as List)
            .map((btn) => '${(btn as Map)['callback_data']}')
            .toList();
        expect(kaCallbacks, contains('ka_chip:estk:SE1'));

        // 4. Scheduled/manual KeepAlive fires while on SE0 -> auto-switches to SE1!
        final kaRun = await service.runKeepAliveNow(se1Iccid);
        expect(kaRun['state'], equals('waiting_for_service'));
        expect(kaRun['target'], equals('SE1 Secondary HK'));
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe1));

        // 5. After dwell finishes, revert returns to SE0 default card.
        final revertRes = await service.revertProfile();
        expect(revertRes['state'], equals('reverted'));
        expect(revertRes['profile'], equals('SE0 Primary UK'));
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe0));
      },
    );

    test(
      'hot-swapping SIM1 from ESTK MAX to single-chip card resets detection and rollback safely',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // 1. Initialize on ESTK MAX and set SE0 default (stores chipSelector: estk:SE0).
        await service.setDefaultProfile();

        // 2. Physically swap SIM1 to a single-chip 9eSIM-like card with different ATR.
        await adapter.disconnect();
        adapter.slots['omapi:SIM1'] = _FakeSlotCard.standardSim1WithTwoProfiles();

        // /readers must NOT falsely show SE0/SE1 from stale ESTK cache.
        final readersAfterSwap = await service.handleTelegramUpdateForTesting({
          'update_id': 95,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/readers',
          },
        }, chatId);
        expect('${readersAfterSwap!['text']}', isNot(contains('estk:SE0')));
        expect('${readersAfterSwap['text']}', isNot(contains('SE0 (主芯片)')));

        // Switching profile on the new single-chip card must NOT try cross-chip ESTK revert.
        final switchRes = await service.switchProfile('SIM1 Backup Card');
        expect(switchRes['state'], equals('waiting_for_service'));

        final revertRes = await service.revertProfile();
        expect(revertRes['state'], equals('reverted'));
        expect(revertRes['profile'], equals('SIM1 Regular Card'));
      },
    );

    test(
      'App UI SE0 -> SE1 switch invalidates 30s resource cache and syncs on no-ATR ROMs',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(exposeAtr: false),
          },
        );
        await AppSettings().markAsEstkMax(_eidSe0);
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // Warm SE0 profile + 30s resource info cache in Telegram.
        final listSe0 = await service.handleTelegramUpdateForTesting({
          'update_id': 100,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/list',
          },
        }, chatId);
        expect('${listSe0!['text']}', contains(_eidSe0));

        // Simulate App UI switching to SE1 on a ROM that hides ATR (__NO_ATR__ fallback).
        await AppSettings().setPreferredEstkAid(
          'omapi:SIM1',
          '__NO_ATR__',
          _estkAidSe1,
        );

        // Immediate /status and /list must reflect SE1 EID (not stale 30s SE0 cache).
        final statusSe1 = await service.handleTelegramUpdateForTesting({
          'update_id': 101,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/status',
          },
        }, chatId);
        expect('${statusSe1!['text']}', contains('SE1 (副芯片)'));
        expect('${statusSe1['text']}', contains(_eidSe1));
      },
    );

    test(
      'returns friendly Chinese errors for /default on 0-active chip and cross-slot mismatch',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMaxWithDisabledSe1(),
            'omapi:SIM2': _FakeSlotCard.standardSim1WithTwoProfiles(),
          },
        );
        await AppSettings().setLastSelectedReader('omapi:SIM1');
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // 1. /default on 0-active SE1 returns friendly Chinese guidance.
        await service.selectReader('estk:SE1');
        final defZeroReply = await service.handleTelegramUpdateForTesting({
          'update_id': 110,
          'message': {
            'chat': {'id': 10000001, 'type': 'private'},
            'from': {'id': 10000001, 'is_bot': false},
            'text': '/default',
          },
        }, chatId);
        expect('${defZeroReply!['text']}', contains('当前芯片暂无已激活的 eSIM'));
        expect(
          '${defZeroReply['text']}',
          isNot(contains('exactly_one_profile_must_be_enabled')),
        );

        // 2. Set default on SIM1 SE0, switch to SIM2, try enabling card -> friendly Chinese error.
        await service.selectReader('estk:SE0');
        await service.setDefaultProfile();
        await service.selectReader('omapi:SIM2');
        final mismatchReply = await service.handleTelegramUpdateForTesting({
          'update_id': 111,
          'callback_query': {
            'id': 'cb_slot_mismatch',
            'from': {'id': 10000001, 'is_bot': false},
            'message': {
              'chat': {'id': 10000001, 'type': 'private'},
            },
            'data': 'use:2',
          },
        }, chatId);
        expect('${mismatchReply!['text']}', contains('默认回滚主卡位于其他物理卡槽'));
        expect(
          '${mismatchReply['text']}',
          isNot(contains('default_profile_reader_mismatch')),
        );
      },
    );

    test(
      'migrates legacy default (without chipSelector) smoothly for cross-chip 5-min switch',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMaxWithDisabledSe1(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // Persist a legacy default saved by an older version (no chipSelector field).
        final se0Profiles = await controller.listProfiles();
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          'remote_gateway.default.v1',
          jsonEncode({
            'iccid': se0Profiles.first.iccid,
            'alias': se0Profiles.first.alias,
            'readerId': 'omapi:SIM1',
          }),
        );

        // Jump directly to 0-active SE1 without running /list on SE0 first.
        await service.selectReader('estk:SE1');
        final tempRes = await service.switchProfile(
          'SE1 Secondary HK',
          duration: const Duration(minutes: 5),
        );
        expect(tempRes['state'], equals('waiting_for_service'));

        // Revert automatically switches back to SE0 and restores SE0 Primary UK!
        final revertRes = await service.revertProfile();
        expect(revertRes['state'], equals('reverted'));
        expect(revertRes['profile'], equals('SE0 Primary UK'));
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe0));
      },
    );

    test(
      'renaming a profile after App UI chip switch emits live SE1 AID instead of stale SE0',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // 1. Select SE0 via Telegram (sets cardStateChange.estkAid to SE0).
        await service.selectReader('estk:SE0');
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe0));

        // 2. User manually switches to SE1 in App UI (updates AppSettings).
        await AppSettings().setPreferredEstkAid(
          'omapi:SIM1',
          _estkAtr,
          _estkAidSe1,
        );

        // 3. Rename profile #1 via Telegram -> cardStateChange must carry SE1, NOT stale SE0.
        final renameRes = await service.renameProfile('1', 'SE1 Renamed HK');
        expect(renameRes['newAlias'], equals('SE1 Renamed HK'));
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe1));
      },
    );

    test(
      'deleting a profile removes its KeepAlive rule so no ghost rule remains',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMaxWithDisabledSe1(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        await service.selectReader('estk:SE1');
        await service.setKeepAliveRule('SE1 Backup JP', intervalDays: 60);
        expect(await service.listKeepAliveRules(), hasLength(1));

        final pending = await service.requestDeleteProfile('SE1 Backup JP');
        final token = '${pending['token']}';
        final deleted = await service.confirmDeleteProfile(token);
        expect(deleted['state'], equals('deleted'));
        expect(await service.listKeepAliveRules(), isEmpty);
      },
    );

    test(
      '/list with >40 profiles caps buttons below Telegram 100-button limit and keeps bottom controls',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMaxWithManySe1Profiles(50),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        final se1Reply = await service.handleTelegramUpdateForTesting({
          'update_id': 120,
          'callback_query': {
            'id': 'cb_many_profiles',
            'from': {'id': 10000001, 'is_bot': false},
            'message': {
              'chat': {'id': 10000001, 'type': 'private'},
            },
            'data': 'reader:estk:SE1',
          },
        }, chatId);
        final text = '${se1Reply!['text']}';
        expect(text.length, lessThanOrEqualTo(4000));
        expect(text, contains('快捷按钮仅展示前 40 个卡位'));

        final keyboard =
            ((se1Reply['reply_markup'] as Map)['inline_keyboard'] as List);
        final allButtons = keyboard.expand((row) => row as List).toList();
        expect(allButtons.length, lessThanOrEqualTo(96));
        final callbacks = allButtons
            .map((btn) => '${(btn as Map)['callback_data']}')
            .toList();
        expect(callbacks, contains('reader:estk:SE0'));
        expect(callbacks, contains('cmd:readers'));
      },
    );

    test(
      'cross-chip KeepAlive without prior /default captures SE0 default and rolls back chip on error',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMaxWithDisabledSe1(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // Register rule on SE1 WITHOUT ever calling setDefaultProfile() on SE0.
        await service.selectReader('estk:SE1');
        final setRes = await service.setKeepAliveRule(
          'SE1 Secondary HK',
          intervalDays: 90,
        );
        final se1Iccid = '${setRes['iccid']}';
        final se1BackupRes = await service.setKeepAliveRule(
          'SE1 Backup JP',
          intervalDays: 90,
        );
        final se1BackupIccid = '${se1BackupRes['iccid']}';

        // Return to SE0 (active profile: SE0 Primary UK, no saved default yet).
        await service.selectReader('estk:SE0');

        // 1. Cross-chip KeepAlive succeeds even on 0-active SE1 without prior /default.
        final kaRun = await service.runKeepAliveNow(se1Iccid);
        expect(kaRun['state'], equals('waiting_for_service'));
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe1));

        // Revert returns to SE0 Primary UK!
        final revertRes = await service.revertProfile();
        expect(revertRes['profile'], equals('SE0 Primary UK'));
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe0));

        // 2. Immediate second cross-chip KeepAlive hits 15s cooldown -> must NOT strand on SE1!
        await expectLater(
          service.runKeepAliveNow(se1BackupIccid),
          throwsA(
            isA<RemoteGatewayException>().having(
              (e) => e.code,
              'code',
              'profile_switch_cooldown',
            ),
          ),
        );
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe0));
        final listAfterCooldown = await controller.listProfiles();
        expect(listAfterCooldown.first.alias, equals('SE0 Primary UK'));
      },
    );

    test(
      'runKeepAliveNow restores original reader and chip when listProfiles throws after switch',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.standardSim1(),
            'omapi:SIM2': _FakeSlotCard.estkMaxWithDisabledSe1(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // Register keep-alive rule on SIM2 / SE1.
        await service.selectReader('omapi:SIM2');
        await service.selectReader('estk:SE1');
        final setRes = await service.setKeepAliveRule(
          'SE1 Secondary HK',
          intervalDays: 90,
        );
        final se1Iccid = '${setRes['iccid']}';

        // 1. Cross-chip failure: start on SIM2 / SE0; fail listProfiles on SE1.
        await service.selectReader('estk:SE0');
        adapter.failNextProfileListForAid = _estkAidSe1;

        await expectLater(
          service.runKeepAliveNow(se1Iccid),
          throwsA(isA<StateError>()),
        );
        expect(controller.selectedReaderId, equals('omapi:SIM2'));
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe0));
        final se0Profiles = await controller.listProfiles();
        expect(se0Profiles.single.alias, equals('SE0 Primary UK'));

        // 2. Cross-reader + chip failure: start on SIM1; fail listProfiles on SIM2 / SE1.
        await service.selectReader('omapi:SIM1');
        adapter.failNextProfileListForAid = _estkAidSe1;

        await expectLater(
          service.runKeepAliveNow(se1Iccid),
          throwsA(isA<StateError>()),
        );
        expect(controller.selectedReaderId, equals('omapi:SIM1'));
        expect(service.cardStateChange.value.readerId, equals('omapi:SIM1'));
        final sim1Profiles = await controller.listProfiles();
        expect(sim1Profiles.single.alias, equals('SIM1 Regular Card'));
      },
    );
  });
}

class _NoopSmsRelay extends SmsRelayService {
  const _NoopSmsRelay() : super();

  @override
  Future<RemoteGatewayConfiguration> loadGatewayConfiguration() async {
    return const RemoteGatewayConfiguration(
      enabled: true,
      apiToken: 'abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG',
      telegramToken: null,
      telegramChatId: null,
      canScheduleExactAlarms: false,
    );
  }

  @override
  Future<void> stopGateway() async {}

  @override
  Future<void> scheduleGatewayRevert(DateTime deadline) async {}

  @override
  Future<void> cancelGatewayRevert() async {}

  @override
  Future<int> retryFailedHistory({String? id}) async => 0;

  @override
  Future<DeviceHealthStatus> getDeviceHealth() async =>
      const DeviceHealthStatus(
        batteryPercent: 95,
        charging: true,
        powerSource: 'AC',
        temperatureCelsius: 30.0,
        networkType: 'Wi-Fi',
      );
}

class _FakeProfileEntry {
  _FakeProfileEntry({
    required this.iccidBcdHex,
    required this.nickname,
    required this.enabled,
  });

  final String iccidBcdHex;
  String nickname;
  bool enabled;
}

class _FakeChipData {
  _FakeChipData({
    required this.eidHex,
    required String iccidBcdHex,
    required String nickname,
    List<_FakeProfileEntry>? profiles,
  }) : profiles =
           profiles ??
           [
             _FakeProfileEntry(
               iccidBcdHex: iccidBcdHex,
               nickname: nickname,
               enabled: true,
             ),
           ];

  final String eidHex;
  final List<_FakeProfileEntry> profiles;
}

class _FakeSlotCard {
  const _FakeSlotCard({
    required this.atr,
    required this.chipsByAid,
  });

  factory _FakeSlotCard.estkMax({bool exposeAtr = true, String? atrOverride}) {
    final se0 = _FakeChipData(
      eidHex: _eidSe0,
      iccidBcdHex: '98100000000000000010',
      nickname: 'SE0 Primary UK',
    );
    final se1 = _FakeChipData(
      eidHex: _eidSe1,
      iccidBcdHex: '98100000000000000020',
      nickname: 'SE1 Secondary HK',
    );
    return _FakeSlotCard(
      atr: atrOverride ?? (exposeAtr ? _estkAtr : null),
      chipsByAid: {
        _estkAidSe0: se0,
        _estkAidSe1: se1,
        _standardIsdrAid: se0,
      },
    );
  }

  factory _FakeSlotCard.singleChipEstk() {
    final se0 = _FakeChipData(
      eidHex: _eidSe0,
      iccidBcdHex: '98100000000000000010',
      nickname: 'SE0 Primary UK',
    );
    return _FakeSlotCard(
      atr: _estkAtr,
      chipsByAid: {
        _estkAidSe0: se0,
        _standardIsdrAid: se0,
      },
    );
  }

  factory _FakeSlotCard.estkMaxWithTwoSe1Profiles() {
    final se0 = _FakeChipData(
      eidHex: _eidSe0,
      iccidBcdHex: '98100000000000000010',
      nickname: 'SE0 Primary UK',
    );
    final se1 = _FakeChipData(
      eidHex: _eidSe1,
      iccidBcdHex: '98100000000000000020',
      nickname: 'SE1 Secondary HK',
      profiles: [
        _FakeProfileEntry(
          iccidBcdHex: '98100000000000000020',
          nickname: 'SE1 Secondary HK',
          enabled: true,
        ),
        _FakeProfileEntry(
          iccidBcdHex: '98100000000000000021',
          nickname: 'SE1 Backup JP',
          enabled: false,
        ),
      ],
    );
    return _FakeSlotCard(
      atr: _estkAtr,
      chipsByAid: {
        _estkAidSe0: se0,
        _estkAidSe1: se1,
        _standardIsdrAid: se0,
      },
    );
  }

  factory _FakeSlotCard.estkMaxWithDisabledSe1() {
    final se0 = _FakeChipData(
      eidHex: _eidSe0,
      iccidBcdHex: '98100000000000000010',
      nickname: 'SE0 Primary UK',
    );
    final se1 = _FakeChipData(
      eidHex: _eidSe1,
      iccidBcdHex: '98100000000000000020',
      nickname: 'SE1 Secondary HK',
      profiles: [
        _FakeProfileEntry(
          iccidBcdHex: '98100000000000000020',
          nickname: 'SE1 Secondary HK',
          enabled: false,
        ),
        _FakeProfileEntry(
          iccidBcdHex: '98100000000000000021',
          nickname: 'SE1 Backup JP',
          enabled: false,
        ),
      ],
    );
    return _FakeSlotCard(
      atr: _estkAtr,
      chipsByAid: {
        _estkAidSe0: se0,
        _estkAidSe1: se1,
        _standardIsdrAid: se0,
      },
    );
  }

  factory _FakeSlotCard.estkMaxWithManySe1Profiles(int count) {
    final se0 = _FakeChipData(
      eidHex: _eidSe0,
      iccidBcdHex: '98100000000000000010',
      nickname: 'SE0 Primary UK',
    );
    final se1Profiles = List<_FakeProfileEntry>.generate(
      count,
      (i) => _FakeProfileEntry(
        iccidBcdHex: '9810000000000001${(i + 10).toString().padLeft(4, '0')}',
        nickname: 'SE1 Card #${i + 1}',
        enabled: i == 0,
      ),
    );
    final se1 = _FakeChipData(
      eidHex: _eidSe1,
      iccidBcdHex: se1Profiles.first.iccidBcdHex,
      nickname: se1Profiles.first.nickname,
      profiles: se1Profiles,
    );
    return _FakeSlotCard(
      atr: _estkAtr,
      chipsByAid: {
        _estkAidSe0: se0,
        _estkAidSe1: se1,
        _standardIsdrAid: se0,
      },
    );
  }

  factory _FakeSlotCard.standardSim1() {
    return _FakeSlotCard(
      atr: _nonEstkAtr,
      chipsByAid: {
        _standardIsdrAid: _FakeChipData(
          eidHex: _eidSim1,
          iccidBcdHex: '98100000000000000099',
          nickname: 'SIM1 Regular Card',
        ),
      },
    );
  }

  factory _FakeSlotCard.standardSim1WithTwoProfiles() {
    return _FakeSlotCard(
      atr: _nonEstkAtr,
      chipsByAid: {
        _standardIsdrAid: _FakeChipData(
          eidHex: _eidSim1,
          iccidBcdHex: '98100000000000000099',
          nickname: 'SIM1 Regular Card',
          profiles: [
            _FakeProfileEntry(
              iccidBcdHex: '98100000000000000099',
              nickname: 'SIM1 Regular Card',
              enabled: true,
            ),
            _FakeProfileEntry(
              iccidBcdHex: '98100000000000000098',
              nickname: 'SIM1 Backup Card',
              enabled: false,
            ),
          ],
        ),
      },
    );
  }

  final String? atr;
  final Map<String, _FakeChipData> chipsByAid;
}

class _FakeDualSlotEstkAdapter extends BaseAdapter {
  _FakeDualSlotEstkAdapter({required this.slots})
    : super(Logger('FakeDualSlotEstkAdapter'));

  final Map<String, _FakeSlotCard> slots;
  String? _lastAtr;
  String? failNextProfileListForAid;

  bool consumeFailProfileList(String aid) {
    final target = failNextProfileListForAid;
    if (target != null && target.toUpperCase() == aid.toUpperCase()) {
      failNextProfileListForAid = null;
      return true;
    }
    return false;
  }

  @override
  Stream<EuiccPortState> get stateStream => const Stream.empty();

  @override
  bool get requiresRefresh => true;

  @override
  bool get supportsRawApdu => false;

  @override
  String? get lastAtr => _lastAtr;

  @override
  Future<List<Reader>> listReaders({bool force = false}) async {
    var index = 1;
    return [
      for (final id in slots.keys)
        Reader(id: id, name: 'SIM ${index++}', source: this),
    ];
  }

  @override
  Future<void> connect(Reader reader) async {
    await disconnect();
    final card = slots[reader.id];
    if (card == null) throw StateError('unknown_reader:${reader.id}');
    _lastAtr = card.atr;
    updateConnectedReader(reader);
  }

  @override
  Future<void> disconnect() async {
    _lastAtr = null;
    updateConnectedReader(null);
  }

  @override
  Future<Channel> openChannel({List<String>? aids}) async {
    final reader = connectedReader;
    if (reader == null) throw StateError('not_connected');
    final card = slots[reader.id]!;
    final candidates = aids ?? const [_standardIsdrAid];
    for (final candidate in candidates) {
      final upper = candidate.toUpperCase();
      final chip = card.chipsByAid[upper];
      if (chip != null) {
        return _FakeEstkChannel(this, upper, chip);
      }
    }
    throw StateError('no_matching_aid:$candidates');
  }

  @override
  Future<Uint8List> sendRawApdu(Uint8List apdu) =>
      throw UnsupportedError('sendRawApdu');
}

class _FakeEstkChannel implements Channel {
  _FakeEstkChannel(this.adapter, this._aid, this._chip);

  @override
  final Adapter adapter;
  final String _aid;
  final _FakeChipData _chip;

  @override
  String? get aid => _aid;

  @override
  int get channelNumber => 1;

  @override
  Future<void> close() async {}

  @override
  Future<Uint8List> transmit(
    int cla,
    int ins,
    int p1,
    int p2, [
    Uint8List? data,
    int? le,
  ]) async {
    // SGP.22 STORE DATA (80 E2 91 00 <ASN.1 command>)
    if (ins == 0xE2 && data != null && data.length >= 2) {
      // BF2D: ProfileInfoListRequest
      if (data[0] == 0xBF && data[1] == 0x2D) {
        if ((adapter as _FakeDualSlotEstkAdapter).consumeFailProfileList(
          _aid,
        )) {
          throw StateError('reader_temporarily_unavailable');
        }
        final payload = ProfileInfoListResponse(
          profileInfoListOk: [
            for (final p in _chip.profiles)
              ProfileInfo(
                iccid: HexUtils.hexToBytes(p.iccidBcdHex),
                profileState: p.enabled
                    ? ProfileState.enabled
                    : ProfileState.disabled,
                profileNickname: p.nickname,
                serviceProviderName: 'ESTK Carrier',
                profileName: p.nickname,
                profileClass: ProfileClass.operational,
              ),
          ],
        ).encode();
        return _withSw9000(payload);
      }
      // BF31: EnableProfileRequest
      if (data[0] == 0xBF && data[1] == 0x31) {
        final req = EnableProfileRequest.decode(data);
        final targetBytes = req.profileIdentifier?.iccid;
        final targetHex = targetBytes == null
            ? null
            : HexUtils.bytesToHex(targetBytes).toUpperCase();
        final exists = targetHex != null &&
            _chip.profiles.any((p) => p.iccidBcdHex.toUpperCase() == targetHex);
        if (!exists) {
          final payload = const EnableProfileResponse(
            enableResult: EnableProfileResponse_enableResult.iccidOrAidNotFound,
          ).encode();
          return _withSw9000(payload);
        }
        for (final p in _chip.profiles) {
          p.enabled = p.iccidBcdHex.toUpperCase() == targetHex;
        }
        final payload = const EnableProfileResponse(
          enableResult: EnableProfileResponse_enableResult.ok,
        ).encode();
        return _withSw9000(payload);
      }
      // BF29: SetNicknameRequest
      if (data[0] == 0xBF && data[1] == 0x29) {
        final req = SetNicknameRequest.decode(data);
        final targetBytes = req.iccid;
        final targetHex = targetBytes == null
            ? null
            : HexUtils.bytesToHex(targetBytes).toUpperCase();
        final matched = targetHex == null
            ? null
            : _chip.profiles
                  .where((p) => p.iccidBcdHex.toUpperCase() == targetHex)
                  .firstOrNull;
        if (matched == null) {
          final payload = const SetNicknameResponse(
            setNicknameResult:
                SetNicknameResponse_setNicknameResult.iccidNotFound,
          ).encode();
          return _withSw9000(payload);
        }
        matched.nickname = req.profileNickname ?? matched.nickname;
        final payload = const SetNicknameResponse(
          setNicknameResult: SetNicknameResponse_setNicknameResult.ok,
        ).encode();
        return _withSw9000(payload);
      }
      // BF33: DeleteProfileRequest
      if (data[0] == 0xBF && data[1] == 0x33) {
        final req = DeleteProfileRequest.decode(data);
        final targetBytes = req.iccid;
        final targetHex = targetBytes == null
            ? null
            : HexUtils.bytesToHex(targetBytes).toUpperCase();
        final idx = targetHex == null
            ? -1
            : _chip.profiles.indexWhere(
                (p) => p.iccidBcdHex.toUpperCase() == targetHex,
              );
        if (idx < 0) {
          final payload = const DeleteProfileResponse(
            deleteResult:
                DeleteProfileResponse_deleteResult.iccidOrAidNotFound,
          ).encode();
          return _withSw9000(payload);
        }
        _chip.profiles.removeAt(idx);
        final payload = const DeleteProfileResponse(
          deleteResult: DeleteProfileResponse_deleteResult.ok,
        ).encode();
        return _withSw9000(payload);
      }
      // BF3E: GetEuiccDataRequest (GetEID)
      if (data[0] == 0xBF && data[1] == 0x3E) {
        final payload = GetEuiccDataResponse(
          eidValue: HexUtils.hexToBytes(_chip.eidHex),
        ).encode();
        return _withSw9000(payload);
      }
    }
    // Unsupported optional command (e.g. GetEuiccInfo2): return 6A88 cleanly.
    return Uint8List.fromList([0x6A, 0x88]);
  }

  static Uint8List _withSw9000(Uint8List payload) =>
      Uint8List.fromList([...payload, 0x90, 0x00]);
}
