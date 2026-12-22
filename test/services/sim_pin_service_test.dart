import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';
import 'package:nlpa2/adapter/euicc_adapter.dart';
import 'package:nlpa2/adapter/omapi/omapi_adapter.dart';
import 'package:nlpa2/services/sim_pin_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SimPinService APDU & SW parsing', () {
    test('encodes 4-8 digit PIN blocks with 0xFF padding', () {
      final block = SimPinService.encodePinBlock('1234');
      expect(block, Uint8List.fromList([0x31, 0x32, 0x33, 0x34, 0xFF, 0xFF, 0xFF, 0xFF]));

      final full = SimPinService.encodePinBlock('12345678');
      expect(full, Uint8List.fromList([0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38]));

      expect(() => SimPinService.encodePinBlock('123'), throwsFormatException);
      expect(() => SimPinService.encodePinBlock('123456789'), throwsFormatException);
      expect(() => SimPinService.encodePinBlock('12ab'), throwsFormatException);
    });

    test('builds valid VERIFY / CHANGE / ENABLE / DISABLE / UNBLOCK APDUs', () {
      expect(
        SimPinService.buildQueryPinStatusApdu(),
        Uint8List.fromList([0x00, 0x20, 0x00, 0x01, 0x00]),
      );
      final verify = SimPinService.buildVerifyPinApdu('0000');
      expect(verify.length, 13);
      expect(verify.sublist(0, 5), [0x00, 0x20, 0x00, 0x01, 0x08]);

      final change = SimPinService.buildChangePinApdu('0000', '2468');
      expect(change.length, 21);
      expect(change.sublist(0, 5), [0x00, 0x24, 0x00, 0x01, 0x10]);

      final enable = SimPinService.buildSetPinEnabledApdu('1234', enabled: true);
      expect(enable[1], 0x28);
      final disable = SimPinService.buildSetPinEnabledApdu('1234', enabled: false);
      expect(disable[1], 0x26);

      final unblock = SimPinService.buildUnblockPinApdu('12345678', '4321');
      expect(unblock.length, 21);
      expect(unblock.sublist(0, 5), [0x00, 0x2C, 0x00, 0x01, 0x10]);
      expect(() => SimPinService.buildUnblockPinApdu('1234', '4321'), throwsFormatException);
    });

    test('parses ETSI status words accurately', () {
      expect(
        SimPinService.parseStatusWord(Uint8List.fromList([0x90, 0x00])).state,
        SimPinState.verified,
      );
      final tries3 = SimPinService.parseStatusWord(Uint8List.fromList([0x63, 0xC3]));
      expect(tries3.state, SimPinState.pinRequired);
      expect(tries3.remainingAttempts, 3);
      expect(tries3.isLastAttempt, isFalse);

      final tries1 = SimPinService.parseStatusWord(Uint8List.fromList([0x63, 0xC1]));
      expect(tries1.state, SimPinState.pinRequired);
      expect(tries1.isLastAttempt, isTrue);

      expect(
        SimPinService.parseStatusWord(Uint8List.fromList([0x63, 0xC0])).state,
        SimPinState.pukRequired,
      );
      expect(
        SimPinService.parseStatusWord(Uint8List.fromList([0x69, 0x83])).state,
        SimPinState.pukRequired,
      );
      expect(
        SimPinService.parseStatusWord(Uint8List.fromList([0x69, 0x84])).state,
        SimPinState.disabled,
      );
    });

    test('rejects OMAPI and guards last PIN attempt unless confirmed', () async {
      final omapi = OmapiAdapter();
      final omapiReader = Reader(id: 'omapi:0', name: 'SIM1', source: omapi);
      expect(SimPinService.supportsReader(omapiReader), isFalse);

      final adapter = _FakePinAdapter(responses: [
        Uint8List.fromList([0x90, 0x00]), // SELECT USIM
        Uint8List.fromList([0x63, 0xC1]), // Query: 1 attempt left!
      ]);
      final reader = Reader(id: 'ccid:0', name: 'USB CCID', source: adapter);
      await adapter.connect(reader);

      const service = SimPinService();
      final blocked = await service.verifyPin(adapter, reader, '1234');
      expect(blocked.isLastAttempt, isTrue);
      // Should NOT have transmitted the actual VERIFY APDU with PIN bytes.
      expect(adapter.sent.where((a) => a.length == 13 && a[1] == 0x20), isEmpty);
    });

    test('remembers and clears local PIN per ICCID', () async {
      SharedPreferences.setMockInitialValues({});
      const iccid = '8944150000000000001';
      await SimPinService.saveRememberedPin(iccid, '2580');
      expect(await SimPinService.loadRememberedPin(iccid), '2580');
      await SimPinService.clearRememberedPin(iccid);
      expect(await SimPinService.loadRememberedPin(iccid), isNull);
    });
  });
}

class _FakePinAdapter extends BaseAdapter {
  _FakePinAdapter({required this.responses}) : super(Logger('FakePinAdapter'));
  final List<Uint8List> responses;
  final List<Uint8List> sent = [];
  int _idx = 0;

  @override
  bool get supportsRawApdu => true;
  @override
  Future<List<Reader>> listReaders({bool force = false}) async => [];
  @override
  Future<void> connect(Reader reader) async => updateConnectedReader(reader);
  @override
  Future<void> disconnect() async => updateConnectedReader(null);
  @override
  Future<Channel> openChannel({List<String>? aids}) => throw UnimplementedError();
  @override
  Future<Uint8List> sendRawApdu(Uint8List apdu) async {
    sent.add(apdu);
    if (_idx >= responses.length) return Uint8List.fromList([0x90, 0x00]);
    return responses[_idx++];
  }
  @override
  Stream<EuiccPortState> get stateStream => const Stream.empty();
  @override
  bool get requiresRefresh => false;
  @override
  String? get lastAtr => null;
}
