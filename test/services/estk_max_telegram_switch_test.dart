import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';
import 'package:nlpa2/adapter/euicc_adapter.dart';
import 'package:nlpa2/logic/profile_manager.dart';
import 'package:nlpa2/models/asn1/rsp_definitions.g.dart';
import 'package:nlpa2/services/remote_gateway_service.dart';
import 'package:nlpa2/services/remote_profile_controller.dart';
import 'package:nlpa2/services/sms_relay_service.dart';
import 'package:nlpa2/settings/app_settings.dart';
import 'package:nlpa2/utils/error_codes.dart';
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

    test(
      'switching or reverting to a regular reader after ESTK SE0/SE1 clears stale estkAid',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(),
            'omapi:SIM2': _FakeSlotCard.standardSim1WithTwoProfiles(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // 1. Select ESTK SE1 on SIM1 -> cardStateChange carries SE1 AID.
        await service.selectReader('omapi:SIM1');
        await service.selectReader('estk:SE1');
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe1));

        // 2. Switch to regular SIM2 via controller directly (as App UI does) and
        //    switch profiles -> cardStateChange must clear stale SE1 AID.
        await controller.selectReader('omapi:SIM2');
        final switchRes = await service.switchProfile('SIM1 Backup Card');
        expect(switchRes['state'], equals('waiting_for_service'));
        expect(service.cardStateChange.value.readerId, equals('omapi:SIM2'));
        expect(service.cardStateChange.value.estkAid, equals(''));

        // 3. Revert back to regular SIM2 default (clears active session).
        final firstRevert = await service.revertProfile();
        expect(firstRevert['state'], equals('reverted'));

        // 4. Switch to SIM1 / SE1, then revert with no active session while
        //    regular SIM2 default is already enabled -> must still clear SE1 AID.
        await service.selectReader('omapi:SIM1');
        await service.selectReader('estk:SE1');
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe1));

        final secondRevert = await service.revertProfile();
        expect(secondRevert['state'], equals('reverted'));
        expect(controller.selectedReaderId, equals('omapi:SIM2'));
        expect(service.cardStateChange.value.readerId, equals('omapi:SIM2'));
        expect(service.cardStateChange.value.estkAid, equals(''));
      },
    );

    test(
      'hot-swapping same reader slot from ESTK SE1 to regular card clears stale estkAid on switch',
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

        await service.selectReader('estk:SE1');
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe1));

        // Replace ESTK MAX in SIM1 with a single-chip regular card.
        await adapter.disconnect();
        adapter.slots['omapi:SIM1'] = _FakeSlotCard.standardSim1WithTwoProfiles();

        final switchRes = await service.switchProfile('SIM1 Backup Card');
        expect(switchRes['state'], equals('waiting_for_service'));
        expect(service.cardStateChange.value.readerId, equals('omapi:SIM1'));
        expect(service.cardStateChange.value.estkAid, equals(''));
      },
    );

    test(
      'cross-reader KeepAlive succeeds when default is on SIM1 and target rule is on SIM2/SE1, then reverts to SIM1',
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

        // Save default on regular SIM1.
        await service.selectReader('omapi:SIM1');
        await service.setDefaultProfile();

        // Register keep-alive rule on SIM2 / SE1.
        await service.selectReader('omapi:SIM2');
        await service.selectReader('estk:SE1');
        final setRes = await service.setKeepAliveRule(
          'SE1 Secondary HK',
          intervalDays: 90,
        );
        final se1Iccid = '${setRes['iccid']}';

        // Return to SIM1 and trigger cross-reader keep-alive.
        await service.selectReader('omapi:SIM1');
        expect(service.cardStateChange.value.estkAid, equals(''));

        final kaRun = await service.runKeepAliveNow(se1Iccid);
        expect(kaRun['state'], equals('waiting_for_service'));
        expect(kaRun['target'], equals('SE1 Secondary HK'));
        expect(kaRun['keepAlive'], isTrue);
        expect(controller.selectedReaderId, equals('omapi:SIM2'));
        expect(service.cardStateChange.value.readerId, equals('omapi:SIM2'));
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe1));

        // Revert must switch back to SIM1 (not SIM2) and clear ESTK AID.
        final revertRes = await service.revertProfile();
        expect(revertRes['state'], equals('reverted'));
        expect(revertRes['profile'], equals('SIM1 Regular Card'));
        expect(controller.selectedReaderId, equals('omapi:SIM1'));
        expect(service.cardStateChange.value.readerId, equals('omapi:SIM1'));
        expect(service.cardStateChange.value.estkAid, equals(''));
        final sim1Profiles = await controller.listProfiles();
        expect(sim1Profiles.single.alias, equals('SIM1 Regular Card'));
      },
    );

    test(
      'cross-reader KeepAlive from ESTK SIM1/SE0 default to regular SIM2 clears AID during dwell and reverts to SIM1/SE0',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(),
            'omapi:SIM2': _FakeSlotCard.standardSim1WithTwoProfiles(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // Save default on SIM1 / SE0.
        await service.selectReader('omapi:SIM1');
        await service.selectReader('estk:SE0');
        await service.setDefaultProfile();

        // Register keep-alive rule on regular SIM2.
        await service.selectReader('omapi:SIM2');
        final setRes = await service.setKeepAliveRule(
          'SIM1 Backup Card',
          intervalDays: 90,
        );
        final sim2BackupIccid = '${setRes['iccid']}';

        // Return to SIM1 / SE0 and trigger cross-reader keep-alive to regular SIM2.
        await service.selectReader('omapi:SIM1');
        await service.selectReader('estk:SE0');
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe0));

        final kaRun = await service.runKeepAliveNow(sim2BackupIccid);
        expect(kaRun['state'], equals('waiting_for_service'));
        expect(controller.selectedReaderId, equals('omapi:SIM2'));
        expect(service.cardStateChange.value.readerId, equals('omapi:SIM2'));
        expect(service.cardStateChange.value.estkAid, equals(''));

        // Revert returns to SIM1 / SE0 with SE0 AID restored.
        final revertRes = await service.revertProfile();
        expect(revertRes['state'], equals('reverted'));
        expect(revertRes['profile'], equals('SE0 Primary UK'));
        expect(controller.selectedReaderId, equals('omapi:SIM1'));
        expect(service.cardStateChange.value.readerId, equals('omapi:SIM1'));
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe0));
      },
    );

    test(
      'cross-chip and cross-reader KeepAlive restore original chip/reader when target profile is already enabled',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(),
            'omapi:SIM2': _FakeSlotCard.standardSim1(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // Register keep-alive rules for profiles that are ALREADY enabled on
        // SIM1/SE1 and on regular SIM2.
        await service.selectReader('omapi:SIM1');
        await service.selectReader('estk:SE1');
        final se1Rule = await service.setKeepAliveRule(
          'SE1 Secondary HK',
          intervalDays: 90,
        );
        final se1Iccid = '${se1Rule['iccid']}';

        await service.selectReader('omapi:SIM2');
        final sim2Rule = await service.setKeepAliveRule(
          'SIM1 Regular Card',
          intervalDays: 90,
        );
        final sim2Iccid = '${sim2Rule['iccid']}';

        // Return to SIM1 / SE0.
        await service.selectReader('omapi:SIM1');
        await service.selectReader('estk:SE0');
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe0));

        // 1. Cross-chip already-active must restore SE0 instead of stranding on SE1.
        final kaSe1 = await service.runKeepAliveNow(se1Iccid);
        expect(kaSe1['state'], equals('already_active'));
        expect(kaSe1['keepAlive'], isTrue);
        expect(controller.selectedReaderId, equals('omapi:SIM1'));
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe0));
        expect(
          (await controller.listProfiles()).single.alias,
          equals('SE0 Primary UK'),
        );

        // 2. Cross-reader already-active must restore SIM1/SE0 instead of stranding on SIM2.
        final kaSim2 = await service.runKeepAliveNow(sim2Iccid);
        expect(kaSim2['state'], equals('already_active'));
        expect(kaSim2['keepAlive'], isTrue);
        expect(controller.selectedReaderId, equals('omapi:SIM1'));
        expect(service.cardStateChange.value.readerId, equals('omapi:SIM1'));
        expect(service.cardStateChange.value.estkAid, equals(_estkAidSe0));
        expect(
          (await controller.listProfiles()).single.alias,
          equals('SE0 Primary UK'),
        );
      },
    );

    test(
      'hot-swapping ESTK MAX to regular eUICC on no-ATR ROM invalidates cached AID and re-probes',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(exposeAtr: false),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // 1. Select SE1 and read profiles on ESTK MAX with empty ATR.
        await service.selectReader('estk:SE1');
        final se1Profiles = await controller.listProfiles();
        expect(se1Profiles.single.alias, equals('SE1 Secondary HK'));
        expect(
          AppSettings().getPreferredEstkAid('omapi:SIM1', '__NO_ATR__'),
          equals(_estkAidSe1),
        );
        // Even if adapter still holds a stale currentEid across swap.
        adapter.currentEid = _eidSe1;

        // 2. Hot-swap to a regular single-chip eUICC that ALSO returns empty ATR.
        await adapter.disconnect();
        adapter.slots['omapi:SIM1'] = _FakeSlotCard.standardSim1WithTwoProfiles(
          exposeAtr: false,
        );

        // /readers must re-probe instead of trusting cached SE1 AID / EID.
        final readersAfterSwap = await service.listReaders();
        expect(
          readersAfterSwap.any((r) => '${r['id']}'.startsWith('estk:')),
          isFalse,
        );
        expect(
          AppSettings().getPreferredEstkAid('omapi:SIM1', '__NO_ATR__'),
          isNull,
        );

        // Profile operations must target the regular card cleanly with empty estkAid.
        final switchRes = await service.switchProfile('SIM1 Backup Card');
        expect(switchRes['state'], equals('waiting_for_service'));
        expect(service.cardStateChange.value.estkAid, equals(''));

        final revertRes = await service.revertProfile();
        expect(revertRes['state'], equals('reverted'));
        expect(revertRes['profile'], equals('SIM1 Regular Card'));
      },
    );

    test(
      'hot-swapping ESTK MAX (with ATR) to regular eUICC (empty ATR) clears stale AID via listProfiles and listReaders',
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

        await service.selectReader('estk:SE1');
        expect(
          (await controller.listProfiles()).single.alias,
          equals('SE1 Secondary HK'),
        );

        // Swap to a regular card whose ROM reports empty ATR; call listProfiles first.
        await adapter.disconnect();
        adapter.slots['omapi:SIM1'] = _FakeSlotCard.standardSim1WithTwoProfiles(
          exposeAtr: false,
        );

        final regularProfiles = await controller.listProfiles();
        expect(regularProfiles.first.alias, equals('SIM1 Regular Card'));

        final readersAfterSwap = await service.listReaders();
        expect(
          readersAfterSwap.any((r) => '${r['id']}'.startsWith('estk:')),
          isFalse,
        );
      },
    );

    test(
      'switching from ESTK SIM1 to regular SIM2 clears adapter.currentEid so SIM1 EID does not misclassify SIM2',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(),
            'omapi:SIM2': _FakeSlotCard.standardSim1(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // 1. Read SE0, then switch to SE1 on SIM1 -> adapter.currentEid tracks SE1 EID.
        await service.selectReader('omapi:SIM1');
        await controller.listProfiles();
        expect(adapter.currentEid, equals(_eidSe0));

        await service.selectReader('estk:SE1');
        expect(adapter.currentEid, equals(_eidSe1));
        await AppSettings().markAsEstkMax(_eidSe1);

        // Listing readers on SIM1/SE1 must keep SE1 selected (no false EID mismatch).
        final sim1Readers = await service.listReaders();
        final se1Entry = sim1Readers
            .where((r) => r['id'] == 'estk:SE1')
            .firstOrNull;
        expect(se1Entry, isNotNull);
        expect(se1Entry!['selected'], isTrue);

        // 2. Switch to regular SIM2 -> adapter.currentEid must be cleared on reader change
        //    so SIM1's ESTK EID cannot falsely flag regular SIM2 as ESTK MAX.
        await service.selectReader('omapi:SIM2');
        final sim2Readers = await service.listReaders();
        expect(adapter.currentEid, isNull);
        expect(
          sim2Readers.any((r) => '${r['id']}'.startsWith('estk:')),
          isFalse,
        );
      },
    );

    test(
      'ProfileManager preserves explicit pre-connect eSTK working AID on masked non-eSTK ATR cards',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(atrOverride: _nonEstkAtr),
          },
        );
        final manager = ProfileManager(adapter);
        final reader = (await adapter.listReaders()).single;

        // Persist SE0 as the old preference for this masked ATR.
        await AppSettings().setPreferredEstkAid(
          reader.id,
          _nonEstkAtr,
          _estkAidSe0,
        );

        // Caller selects SE1 while reader is disconnected (simulating local
        // _switchEstkSlot before _listProfiles finishes connecting).
        expect(adapter.connectedReader, isNull);
        manager.setWorkingAid(reader.id, _estkAidSe1);

        // Connect exposes a standard/non-eSTK ATR; openSession must NOT discard
        // the pending explicit SE1 selection in favor of persisted SE0.
        await adapter.connect(reader);
        final channel = await manager.openSession();
        try {
          expect(channel.aid?.toUpperCase(), equals(_estkAidSe1));
        } finally {
          await channel.close();
        }
      },
    );

    test(
      'ProfileManager still discards historical empty-ATR eSTK AID after hot-swap to regular card',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(exposeAtr: false),
          },
        );
        final manager = ProfileManager(adapter);
        final reader = (await adapter.listReaders()).single;

        // Open SE1 on a no-ATR ESTK MAX card so openSession records a
        // non-pending historical entry with empty ATR.
        manager.setWorkingAid(reader.id, _estkAidSe1);
        await adapter.connect(reader);
        final se1Channel = await manager.openSession();
        expect(se1Channel.aid?.toUpperCase(), equals(_estkAidSe1));
        await se1Channel.close();

        // Hot-swap to a regular card exposing a non-eSTK ATR.
        await adapter.disconnect();
        adapter.slots['omapi:SIM1'] = _FakeSlotCard.standardSim1();
        await adapter.connect(reader);

        final regularChannel = await manager.openSession();
        try {
          expect(regularChannel.aid?.toUpperCase(), equals(_standardIsdrAid));
        } finally {
          await regularChannel.close();
        }
      },
    );

    test(
      'runKeepAliveNow resolves cross-slot rule even when current chip has no profiles',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.emptySim1(),
            'omapi:SIM2': _FakeSlotCard.estkMaxWithTwoSe1Profiles(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // Save default card and keep-alive rule on SIM2 / SE1.
        await service.selectReader('omapi:SIM2');
        await service.selectReader('estk:SE1');
        await service.setDefaultProfile();
        await service.setKeepAliveRule('SE1 Backup JP', intervalDays: 30);

        // Move to SIM1, whose chip currently holds zero profiles.
        await service.selectReader('omapi:SIM1');
        expect(await controller.listProfiles(), isEmpty);

        // Cross-slot rule must still be resolved rather than aborting with no_profiles.
        final res = await service.runKeepAliveNow('SE1 Backup JP');
        expect(res['keepAlive'], isTrue);
        expect(res['state'], equals('waiting_for_service'));
        expect(res['target'], equals('SE1 Backup JP'));
        expect(controller.selectedReaderId, equals('omapi:SIM2'));

        // Without a matching cross-slot rule, an empty chip still reports no_profiles.
        await service.revertProfile();
        await service.selectReader('omapi:SIM1');
        await expectLater(
          service.runKeepAliveNow('Nonexistent Card'),
          throwsA(
            isA<RemoteGatewayException>().having(
              (e) => e.code,
              'code',
              equals('no_profiles'),
            ),
          ),
        );
      },
    );

    test(
      'transient SE1 probe failure on empty-ATR ROM preserves saved SE1 selection for retry',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(exposeAtr: false),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        await AppSettings().setLastSelectedReader('omapi:SIM1');

        // Select SE1 on an empty-ATR ROM so __NO_ATR__ persists SE1.
        await controller.selectReader('estk:SE1');
        expect(
          AppSettings().getPreferredEstkAid('omapi:SIM1', '__NO_ATR__'),
          equals(_estkAidSe1),
        );

        // Simulate a transient OMAPI error during SIM reset when listing readers.
        adapter.failNextOpenChannelError = AppException(
          AppErrorCode.ERROR_OMAPI_CHANNEL_OPEN_FAILED,
          originalError: PlatformException(
            code: 'NOT_CONNECTED',
            message: 'No session for reader SIM1',
          ),
        );

        final readersDuringReset = await controller.listReaders();
        expect(
          AppSettings().getPreferredEstkAid('omapi:SIM1', '__NO_ATR__'),
          equals(_estkAidSe1),
        );
        expect(
          readersDuringReset.any((r) => r.id == 'estk:SE1' && r.selected),
          isTrue,
        );

        // Once the card settles, subsequent profile read stays on SE1.
        final profiles = await controller.listProfiles();
        expect(profiles.single.alias, equals('SE1 Secondary HK'));
      },
    );

    test(
      'transient SE1 probe failure on masked-ATR ROM does not cache false, while definitive unsupported does',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(atrOverride: _nonEstkAtr),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        await AppSettings().setLastSelectedReader('omapi:SIM1');

        // First probe fails transiently during SIM reset.
        adapter.failNextOpenChannelError = AppException(
          AppErrorCode.ERROR_OMAPI_READER_NOT_AVAILABLE,
          message: 'SIM resetting',
        );
        final firstReaders = await controller.listReaders();
        expect(
          firstReaders.any((r) => r.id.startsWith('estk:')),
          isFalse,
        );

        // Next call must re-probe (not use a cached false) and detect ESTK MAX.
        final secondReaders = await controller.listReaders();
        expect(
          secondReaders.any((r) => r.id == 'estk:SE1'),
          isTrue,
        );

        // Definitive AID-not-found on a regular card still caches false for that ATR.
        final regularAdapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.standardSim1(),
          },
        );
        final regularController = LpaRemoteProfileControl(
          adapter: regularAdapter,
        );
        await AppSettings().setLastSelectedReader('omapi:SIM1');

        final regFirst = await regularController.listReaders();
        expect(regFirst.any((r) => r.id.startsWith('estk:')), isFalse);
        expect(regularAdapter.openChannelCount, equals(1));

        final regSecond = await regularController.listReaders();
        expect(regSecond.any((r) => r.id.startsWith('estk:')), isFalse);
        expect(regularAdapter.openChannelCount, equals(1));
      },
    );

    test(
      '_readProfiles validates selected SE1 chip on ISD-R fallback: retries SE1 on recovery and throws retryable error while unavailable',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(exposeAtr: false),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        await AppSettings().setLastSelectedReader('omapi:SIM1');

        await controller.selectReader('estk:SE1');
        expect(
          AppSettings().getPreferredEstkAid('omapi:SIM1', '__NO_ATR__'),
          equals(_estkAidSe1),
        );

        // Case 1: openSession() transiently skips SE1 and falls back to
        // standard ISD-R, and the follow-up SE1 probe also hits a transient
        // error -> must NOT return SE0 profiles; must throw a retryable error
        // while keeping SE1 selected.
        adapter.skipAidOnceOnMultiAidOpen = _estkAidSe1;
        adapter.onBeforeOpenChannel = (aids) {
          if (aids != null &&
              aids.length == 1 &&
              aids.single.toUpperCase() == _estkAidSe1) {
            adapter.onBeforeOpenChannel = null;
            return AppException(
              AppErrorCode.ERROR_OMAPI_READER_NOT_AVAILABLE,
              message: 'SE1 temporarily busy',
            );
          }
          return null;
        };
        await expectLater(
          controller.listProfiles(),
          throwsA(
            isA<AppException>().having(
              (e) => e.code,
              'code',
              equals(AppErrorCode.ERROR_OMAPI_CHANNEL_OPEN_FAILED),
            ),
          ),
        );
        expect(
          AppSettings().getPreferredEstkAid('omapi:SIM1', '__NO_ATR__'),
          equals(_estkAidSe1),
        );

        // Once settled, next read must return SE1's profiles.
        expect(
          (await controller.listProfiles()).single.alias,
          equals('SE1 Secondary HK'),
        );

        // Case 2: openSession() falls back once, and dedicated SE1 probe
        // confirms SE1 recovered -> must immediately re-read SE1 and return
        // SE1 profiles (never SE0's).
        adapter.skipAidOnceOnMultiAidOpen = _estkAidSe1;
        final recoveredProfiles = await controller.listProfiles();
        expect(recoveredProfiles.single.alias, equals('SE1 Secondary HK'));
        expect(
          AppSettings().getPreferredEstkAid('omapi:SIM1', '__NO_ATR__'),
          equals(_estkAidSe1),
        );
      },
    );

    test(
      'runKeepAliveNow preserves pending chip restore target across retry rounds and stamps rule only after restore succeeds',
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

        // Configure keep-alive rule on SE1 (where SE1 Secondary HK is already active),
        // then return to SE0.
        await service.selectReader('estk:SE1');
        await service.setKeepAliveRule('SE1 Secondary HK', intervalDays: 30);
        final initialLastRun =
            (await service.listKeepAliveRules()).single['lastRunEpochMillis']
                as int;
        await service.selectReader('estk:SE0');

        // Round 1: once SE1 is opened, every attempt to reopen SE0 fails ->
        // throws keepalive_restore_failed, leaves lastRunEpochMillis unchanged,
        // and persists SE0 as the pending restore target.
        var se1Visited = false;
        adapter.onBeforeOpenChannel = (aids) {
          final primaryAid = (aids == null || aids.isEmpty)
              ? ''
              : aids.first.toUpperCase();
          if (primaryAid == _estkAidSe1) {
            se1Visited = true;
            return null;
          }
          if (se1Visited && primaryAid == _estkAidSe0) {
            return AppException(
              AppErrorCode.ERROR_OMAPI_READER_NOT_AVAILABLE,
              message: 'SE0 restore failed',
            );
          }
          return null;
        };

        await expectLater(
          service.runKeepAliveNow('SE1 Secondary HK'),
          throwsA(
            isA<RemoteGatewayException>().having(
              (e) => e.code,
              'code',
              equals('keepalive_restore_failed'),
            ),
          ),
        );
        expect(
          (await service.listKeepAliveRules()).single['lastRunEpochMillis'],
          equals(initialLastRun),
        );

        // Round 2: starts while still parked on SE1 and SE0 is still failing ->
        // must NOT lose original SE0 target or falsely succeed on already_active.
        await expectLater(
          service.runKeepAliveNow('SE1 Secondary HK'),
          throwsA(
            isA<RemoteGatewayException>().having(
              (e) => e.code,
              'code',
              equals('keepalive_restore_failed'),
            ),
          ),
        );
        expect(
          (await service.listKeepAliveRules()).single['lastRunEpochMillis'],
          equals(initialLastRun),
        );

        // Round 3: still starting on SE1, SE0 fails once then succeeds on retry ->
        // must restore SE0, clear pending restore, stamp lastRunEpochMillis, and
        // report already_active.
        var remainingRestoreFailures = 1;
        adapter.onBeforeOpenChannel = (aids) {
          final primaryAid = (aids == null || aids.isEmpty)
              ? ''
              : aids.first.toUpperCase();
          if (primaryAid == _estkAidSe0 && remainingRestoreFailures > 0) {
            remainingRestoreFailures--;
            return AppException(
              AppErrorCode.ERROR_OMAPI_READER_NOT_AVAILABLE,
              message: 'transient SE0 busy',
            );
          }
          return null;
        };

        final recovered = await service.runKeepAliveNow('SE1 Secondary HK');
        expect(recovered['state'], equals('already_active'));
        expect(remainingRestoreFailures, equals(0));
        expect(
          (await controller.listProfiles()).single.alias,
          equals('SE0 Primary UK'),
        );
        final rulesAfterRecovery = await service.listKeepAliveRules();
        expect(
          rulesAfterRecovery.single['lastRunEpochMillis'] as int,
          greaterThan(initialLastRun),
        );
      },
    );

    test(
      'runKeepAliveNow preserves pending physical reader restore across retry rounds until SIM1 recovers',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.standardSim1(),
            'omapi:SIM2': _FakeSlotCard.estkMax(),
          },
        );
        final control = _FailOnSelectReaderControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: control,
        );
        await service.start();
        addTearDown(service.stop);

        // Create keep-alive rule on SIM2 / SE1 (already active), then switch to SIM1.
        await service.selectReader('omapi:SIM2');
        await service.selectReader('estk:SE1');
        await service.setKeepAliveRule('SE1 Secondary HK', intervalDays: 30);
        final initialLastRun =
            (await service.listKeepAliveRules()).single['lastRunEpochMillis']
                as int;
        await service.selectReader('omapi:SIM1');

        // Round 1: fails restoring SIM1 -> stays parked on SIM2 with rule unstamped.
        control.failSelector = 'omapi:SIM1';
        await expectLater(
          service.runKeepAliveNow('SE1 Secondary HK'),
          throwsA(
            isA<RemoteGatewayException>().having(
              (e) => e.code,
              'code',
              equals('keepalive_restore_failed'),
            ),
          ),
        );
        expect(control.selectedReaderId, equals('omapi:SIM2'));
        expect(
          (await service.listKeepAliveRules()).single['lastRunEpochMillis'],
          equals(initialLastRun),
        );

        // Round 2: starts from SIM2 while SIM1 still fails -> must keep failing
        // instead of skipping restore on already_active.
        await expectLater(
          service.runKeepAliveNow('SE1 Secondary HK'),
          throwsA(
            isA<RemoteGatewayException>().having(
              (e) => e.code,
              'code',
              equals('keepalive_restore_failed'),
            ),
          ),
        );
        expect(control.selectedReaderId, equals('omapi:SIM2'));
        expect(
          (await service.listKeepAliveRules()).single['lastRunEpochMillis'],
          equals(initialLastRun),
        );

        // Round 3: SIM1 recovers while still parked on SIM2 -> restores SIM1
        // and only then stamps lastRunEpochMillis and reports already_active.
        control.failSelector = null;
        final recovered = await service.runKeepAliveNow('SE1 Secondary HK');
        expect(recovered['state'], equals('already_active'));
        expect(control.selectedReaderId, equals('omapi:SIM1'));
        expect(
          (await service.listKeepAliveRules()).single['lastRunEpochMillis']
              as int,
          greaterThan(initialLastRun),
        );
      },
    );

    test(
      'downloadProfile verifies selected SE1 channel before SM-DP+ auth and refuses to fall back to SE0',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.estkMax(exposeAtr: false),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        await AppSettings().setLastSelectedReader('omapi:SIM1');
        await controller.selectReader('estk:SE1');
        adapter.transmitCount = 0;

        // 1. Transient SE1 unavailability: openSession() falls back to standard
        // ISD-R (SE0) and dedicated SE1 probe hits a transient error -> must
        // throw retryable ERROR_OMAPI_CHANNEL_OPEN_FAILED with zero APDUs sent
        // to SE0, while preserving SE1 preference.
        adapter.skipAidOnceOnMultiAidOpen = _estkAidSe1;
        adapter.onBeforeOpenChannel = (aids) {
          if (aids != null &&
              aids.length == 1 &&
              aids.single.toUpperCase() == _estkAidSe1) {
            adapter.onBeforeOpenChannel = null;
            return AppException(
              AppErrorCode.ERROR_OMAPI_READER_NOT_AVAILABLE,
              message: 'SE1 temporarily busy',
            );
          }
          return null;
        };
        await expectLater(
          controller.downloadProfile(
            'LPA:1\$smdp.example.invalid\$MATCHING-ID-123',
          ),
          throwsA(
            isA<AppException>().having(
              (e) => e.code,
              'code',
              equals(AppErrorCode.ERROR_OMAPI_CHANNEL_OPEN_FAILED),
            ),
          ),
        );
        expect(adapter.transmitCount, equals(0));
        expect(
          AppSettings().getPreferredEstkAid('omapi:SIM1', '__NO_ATR__'),
          equals(_estkAidSe1),
        );

        // 2. Definitive SE1 absence (card swapped to regular eUICC): must refuse
        // to consume the activation code on the swapped card and clear stale SE1.
        await adapter.disconnect();
        adapter.slots['omapi:SIM1'] = _FakeSlotCard.standardSim1WithTwoProfiles(
          exposeAtr: false,
        );
        await expectLater(
          controller.downloadProfile(
            'LPA:1\$smdp.example.invalid\$MATCHING-ID-123',
          ),
          throwsA(
            isA<AppException>().having(
              (e) => e.code,
              'code',
              equals(AppErrorCode.ERROR_ESTK_MAX_NOT_FOUND),
            ),
          ),
        );
        expect(adapter.transmitCount, equals(0));
        expect(
          AppSettings().getPreferredEstkAid('omapi:SIM1', '__NO_ATR__'),
          isNull,
        );
      },
    );

    test(
      'manual /back (revertProfile) with no active session clears pending keep-alive restore target',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.standardSim1(),
            'omapi:SIM2': _FakeSlotCard.estkMax(),
          },
        );
        final control = _FailOnSelectReaderControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: control,
        );
        await service.start();
        addTearDown(service.stop);

        // Set default card to SIM2 / SE0 and keep-alive rule to SIM2 / SE1.
        await service.selectReader('omapi:SIM2');
        await service.selectReader('estk:SE0');
        await service.setDefaultProfile();
        await service.selectReader('estk:SE1');
        await service.setKeepAliveRule('SE1 Secondary HK', intervalDays: 30);

        // Move to SIM1 (different slot from the default card) and fail restore
        // back to SIM1 so a pending keep-alive restore for SIM1 is recorded
        // with no active session.
        await service.selectReader('omapi:SIM1');
        control.failSelector = 'omapi:SIM1';
        await expectLater(
          service.runKeepAliveNow('SE1 Secondary HK'),
          throwsA(
            isA<RemoteGatewayException>().having(
              (e) => e.code,
              'code',
              equals('keepalive_restore_failed'),
            ),
          ),
        );
        final prefs = await SharedPreferences.getInstance();
        expect(
          prefs.getString('remote_gateway.keepalive_restore.v1'),
          isNotNull,
        );

        // User manually runs /back (no active session) to return to default
        // SIM2 / SE0 -> must clear the stale pending restore targeting SIM1.
        control.failSelector = null;
        final revertRes = await service.revertProfile();
        expect(revertRes['state'], equals('reverted'));
        expect(revertRes['profile'], equals('SE0 Primary UK'));
        expect(control.selectedReaderId, equals('omapi:SIM2'));
        expect(
          prefs.getString('remote_gateway.keepalive_restore.v1'),
          isNull,
        );

        // A later keep-alive run starts from SIM2 / SE0 and restores back to
        // SIM2 / SE0 rather than yanking the phone back to SIM1.
        final nextRun = await service.runKeepAliveNow('SE1 Secondary HK');
        expect(nextRun['state'], equals('already_active'));
        expect(control.selectedReaderId, equals('omapi:SIM2'));
        expect(
          (await control.listProfiles()).single.alias,
          equals('SE0 Primary UK'),
        );
      },
    );

    test(
      'explicit phone-side card selection cancels pending keep-alive restore before next maintenance tick',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.standardSim1(),
            'omapi:SIM2': _FakeSlotCard.estkMax(),
          },
        );
        final control = _FailOnSelectReaderControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: control,
        );
        await service.start();
        addTearDown(service.stop);

        // Configure keep-alive rule on SIM2 / SE1, move to SIM1, and force
        // restore to SIM1 to fail so SIM1 is persisted as pending restore.
        await service.selectReader('omapi:SIM2');
        await service.selectReader('estk:SE1');
        await service.setKeepAliveRule('SE1 Secondary HK', intervalDays: 30);
        await service.selectReader('omapi:SIM1');

        control.failSelector = 'omapi:SIM1';
        await expectLater(
          service.runKeepAliveNow('SE1 Secondary HK'),
          throwsA(
            isA<RemoteGatewayException>().having(
              (e) => e.code,
              'code',
              equals('keepalive_restore_failed'),
            ),
          ),
        );
        final prefs = await SharedPreferences.getInstance();
        expect(
          prefs.getString('remote_gateway.keepalive_restore.v1'),
          isNotNull,
        );

        // User explicitly chooses SIM2 on the phone UI (updating AppSettings
        // directly and notifying RemoteGatewayService.instance).
        control.failSelector = null;
        await AppSettings().setLastSelectedReader('omapi:SIM2');
        await RemoteGatewayService.instance
            .cancelPendingKeepAliveRestoreForUserSelection();
        expect(
          prefs.getString('remote_gateway.keepalive_restore.v1'),
          isNull,
        );

        // Next scheduled maintenance pass must respect the phone-side choice
        // and stay on SIM2 instead of restoring old SIM1.
        await service.runScheduledKeepAliveForTesting();
        expect(control.selectedReaderId, equals('omapi:SIM2'));
      },
    );

    test(
      '_sendTelegramReplyWithRetry dispatches webhook only once even when Telegram retries',
      () async {
        final adapter = _FakeDualSlotEstkAdapter(
          slots: {
            'omapi:SIM1': _FakeSlotCard.standardSim1(),
          },
        );
        final controller = LpaRemoteProfileControl(adapter: adapter);
        final service = RemoteGatewayService(
          smsRelay: const _NoopSmsRelay(),
          profiles: controller,
        );
        await service.start();
        addTearDown(service.stop);

        // Case 1: Telegram fails twice, succeeds on 3rd attempt -> Webhook fires once.
        var webhookCalls = 0;
        var telegramCalls = 0;
        await service.sendTelegramReplyWithRetryForTesting(
          'keep-alive notice',
          retryDelays: const [
            Duration(milliseconds: 1),
            Duration(milliseconds: 1),
          ],
          dispatchWebhook: () => webhookCalls++,
          sendTelegram: () async {
            telegramCalls++;
            if (telegramCalls < 3) {
              throw const RemoteGatewayException('telegram_send_failed');
            }
          },
        );
        expect(webhookCalls, equals(1));
        expect(telegramCalls, equals(3));

        // Case 2: Telegram fails all 3 attempts -> Webhook still fires only once.
        webhookCalls = 0;
        telegramCalls = 0;
        await service.sendTelegramReplyWithRetryForTesting(
          'failed telegram notice',
          retryDelays: const [
            Duration(milliseconds: 1),
            Duration(milliseconds: 1),
          ],
          dispatchWebhook: () => webhookCalls++,
          sendTelegram: () async {
            telegramCalls++;
            throw const RemoteGatewayException('telegram_send_failed');
          },
        );
        expect(webhookCalls, equals(1));
        expect(telegramCalls, equals(3));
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

  factory _FakeSlotCard.emptySim1({bool exposeAtr = true}) {
    return _FakeSlotCard(
      atr: exposeAtr ? _nonEstkAtr : null,
      chipsByAid: {
        _standardIsdrAid: _FakeChipData(
          eidHex: _eidSim1,
          iccidBcdHex: '98100000000000000099',
          nickname: 'Empty SIM1',
          profiles: <_FakeProfileEntry>[],
        ),
      },
    );
  }

  factory _FakeSlotCard.standardSim1WithTwoProfiles({bool exposeAtr = true}) {
    return _FakeSlotCard(
      atr: exposeAtr ? _nonEstkAtr : null,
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
  Object? failNextOpenChannelError;
  String? skipAidOnceOnMultiAidOpen;
  Object? Function(List<String>? aids)? onBeforeOpenChannel;
  int openChannelCount = 0;
  int transmitCount = 0;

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
    openChannelCount++;
    final pendingError = failNextOpenChannelError;
    if (pendingError != null) {
      failNextOpenChannelError = null;
      throw pendingError;
    }
    final hookError = onBeforeOpenChannel?.call(aids);
    if (hookError != null) {
      throw hookError;
    }
    final reader = connectedReader;
    if (reader == null) throw StateError('not_connected');
    final card = slots[reader.id]!;
    final candidates = aids ?? const [_standardIsdrAid];
    String? skipAid;
    if (candidates.length > 1 && skipAidOnceOnMultiAidOpen != null) {
      skipAid = skipAidOnceOnMultiAidOpen!.toUpperCase();
      skipAidOnceOnMultiAidOpen = null;
    }
    for (final candidate in candidates) {
      final upper = candidate.toUpperCase();
      if (skipAid != null && upper == skipAid) continue;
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
    (adapter as _FakeDualSlotEstkAdapter).transmitCount++;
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

class _FailOnSelectReaderControl extends LpaRemoteProfileControl {
  _FailOnSelectReaderControl({required super.adapter});

  String? failSelector;

  @override
  Future<RemoteReaderEntry> selectReader(String selector) async {
    if (failSelector != null &&
        selector.trim().toLowerCase() == failSelector!.toLowerCase()) {
      throw StateError('reader_restore_unavailable');
    }
    return super.selectReader(selector);
  }
}
