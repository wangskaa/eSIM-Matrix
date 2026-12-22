import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../adapter/euicc_adapter.dart';
import '../adapter/omapi/omapi_adapter.dart';

/// Current PIN1 verification state reported by a SIM/USIM card (ETSI TS 102.221).
enum SimPinState {
  verified,
  pinRequired,
  pukRequired,
  disabled,
  unsupported,
  error,
}

class SimPinStatus {
  const SimPinStatus({
    required this.state,
    this.remainingAttempts,
    this.statusWord,
    this.message,
  });

  final SimPinState state;
  final int? remainingAttempts;
  final int? statusWord;
  final String? message;

  bool get isLastAttempt =>
      state == SimPinState.pinRequired && remainingAttempts == 1;

  String get swHex => statusWord == null
      ? ''
      : statusWord!.toRadixString(16).toUpperCase().padLeft(4, '0');
}

/// Pure ISO 7816-4 / ETSI TS 102.221 SIM PIN1 & PUK1 management over external
/// raw-APDU readers (USB CCID / BLE).
class SimPinService {
  const SimPinService();

  static const int pin1Ref = 0x01;
  static const int _padByte = 0xFF;
  static final Uint8List _selectUsimAidPrefix = Uint8List.fromList([
    0x00,
    0xA4,
    0x04,
    0x04,
    0x07,
    0xA0,
    0x00,
    0x00,
    0x00,
    0x87,
    0x10,
    0x02,
  ]);

  static bool isValidPin(String pin) => RegExp(r'^\d{4,8}$').hasMatch(pin);

  static bool isValidPuk(String puk) => RegExp(r'^\d{8}$').hasMatch(puk);

  /// Encodes a 4-8 digit ASCII PIN into an 8-byte 0xFF-padded block.
  static Uint8List encodePinBlock(String pin) {
    if (!isValidPin(pin)) {
      throw const FormatException('PIN must be 4 to 8 digits');
    }
    final block = Uint8List(8)..fillRange(0, 8, _padByte);
    for (var i = 0; i < pin.length; i++) {
      block[i] = pin.codeUnitAt(i);
    }
    return block;
  }

  /// Encodes an 8-digit ASCII PUK into an 8-byte block.
  static Uint8List encodePukBlock(String puk) {
    if (!isValidPuk(puk)) {
      throw const FormatException('PUK must be exactly 8 digits');
    }
    return Uint8List.fromList(puk.codeUnits);
  }

  /// VERIFY PIN with Lc=0 queries retry counter without consuming an attempt.
  static Uint8List buildQueryPinStatusApdu({int pinRef = pin1Ref}) =>
      Uint8List.fromList([0x00, 0x20, 0x00, pinRef, 0x00]);

  static Uint8List buildVerifyPinApdu(String pin, {int pinRef = pin1Ref}) {
    final block = encodePinBlock(pin);
    return Uint8List.fromList([0x00, 0x20, 0x00, pinRef, 0x08, ...block]);
  }

  static Uint8List buildChangePinApdu(
    String oldPin,
    String newPin, {
    int pinRef = pin1Ref,
  }) {
    final oldBlock = encodePinBlock(oldPin);
    final newBlock = encodePinBlock(newPin);
    return Uint8List.fromList([
      0x00,
      0x24,
      0x00,
      pinRef,
      0x10,
      ...oldBlock,
      ...newBlock,
    ]);
  }

  static Uint8List buildSetPinEnabledApdu(
    String pin, {
    required bool enabled,
    int pinRef = pin1Ref,
  }) {
    final ins = enabled ? 0x28 : 0x26;
    final block = encodePinBlock(pin);
    return Uint8List.fromList([0x00, ins, 0x00, pinRef, 0x08, ...block]);
  }

  static Uint8List buildUnblockPinApdu(
    String puk,
    String newPin, {
    int pinRef = pin1Ref,
  }) {
    final pukBlock = encodePukBlock(puk);
    final pinBlock = encodePinBlock(newPin);
    return Uint8List.fromList([
      0x00,
      0x2C,
      0x00,
      pinRef,
      0x10,
      ...pukBlock,
      ...pinBlock,
    ]);
  }

  static SimPinStatus parseStatusWord(Uint8List response) {
    if (response.length < 2) {
      return const SimPinStatus(
        state: SimPinState.error,
        message: 'Truncated APDU response from SIM card',
      );
    }
    final sw1 = response[response.length - 2];
    final sw2 = response[response.length - 1];
    final sw = (sw1 << 8) | sw2;

    if (sw == 0x9000) {
      return SimPinStatus(
        state: SimPinState.verified,
        statusWord: sw,
        message: 'PIN verified / not blocking',
      );
    }
    if (sw1 == 0x63 && (sw2 & 0xF0) == 0xC0) {
      final remaining = sw2 & 0x0F;
      if (remaining == 0) {
        return SimPinStatus(
          state: SimPinState.pukRequired,
          remainingAttempts: 0,
          statusWord: sw,
          message: 'PIN is blocked (0 attempts left); PUK required',
        );
      }
      return SimPinStatus(
        state: SimPinState.pinRequired,
        remainingAttempts: remaining,
        statusWord: sw,
        message: '$remaining PIN attempt(s) remaining',
      );
    }
    if (sw == 0x6983) {
      return SimPinStatus(
        state: SimPinState.pukRequired,
        remainingAttempts: 0,
        statusWord: sw,
        message: 'PIN blocked (SW=6983); PUK required to unblock',
      );
    }
    if (sw == 0x6984 || sw == 0x6985) {
      return SimPinStatus(
        state: SimPinState.disabled,
        statusWord: sw,
        message: 'PIN verification is disabled or not required on this SIM',
      );
    }
    if (sw == 0x6A88 || sw == 0x6D00 || sw == 0x6E00) {
      return SimPinStatus(
        state: SimPinState.unsupported,
        statusWord: sw,
        message: 'Card did not expose PIN1 on this channel (SW=${sw.toRadixString(16).toUpperCase()})',
      );
    }
    return SimPinStatus(
      state: SimPinState.error,
      statusWord: sw,
      message: 'SIM returned SW=${sw.toRadixString(16).toUpperCase().padLeft(4, '0')}',
    );
  }

  static bool supportsReader(Reader? reader, {Adapter? adapter}) {
    if (reader == null) return false;
    final source = reader.source;
    if (source is OmapiAdapter || adapter is OmapiAdapter) return false;
    return source.supportsRawApdu && (adapter?.supportsRawApdu ?? true);
  }

  Future<SimPinStatus> checkStatus(Adapter adapter, Reader reader) =>
      _execute(adapter, reader, () async {
        final raw = await _sendWithUsimFallback(
          reader.source,
          buildQueryPinStatusApdu(),
        );
        return parseStatusWord(raw);
      });

  Future<SimPinStatus> verifyPin(
    Adapter adapter,
    Reader reader,
    String pin, {
    bool allowLastAttempt = false,
  }) => _execute(adapter, reader, () async {
    final before = parseStatusWord(
      await _sendWithUsimFallback(reader.source, buildQueryPinStatusApdu()),
    );
    if (before.state == SimPinState.pukRequired) {
      return before;
    }
    if (before.isLastAttempt && !allowLastAttempt) {
      return const SimPinStatus(
        state: SimPinState.pinRequired,
        remainingAttempts: 1,
        message: 'Only 1 PIN attempt left. Confirm explicitly to avoid locking into PUK.',
      );
    }
    final raw = await _sendWithUsimFallback(
      reader.source,
      buildVerifyPinApdu(pin),
    );
    return parseStatusWord(raw);
  });

  Future<SimPinStatus> changePin(
    Adapter adapter,
    Reader reader, {
    required String oldPin,
    required String newPin,
  }) => _execute(adapter, reader, () async {
    final raw = await _sendWithUsimFallback(
      reader.source,
      buildChangePinApdu(oldPin, newPin),
    );
    return parseStatusWord(raw);
  });

  Future<SimPinStatus> setPinEnabled(
    Adapter adapter,
    Reader reader, {
    required String pin,
    required bool enabled,
  }) => _execute(adapter, reader, () async {
    final raw = await _sendWithUsimFallback(
      reader.source,
      buildSetPinEnabledApdu(pin, enabled: enabled),
    );
    return parseStatusWord(raw);
  });

  Future<SimPinStatus> unblockPin(
    Adapter adapter,
    Reader reader, {
    required String puk,
    required String newPin,
  }) => _execute(adapter, reader, () async {
    final raw = await _sendWithUsimFallback(
      reader.source,
      buildUnblockPinApdu(puk, newPin),
    );
    return parseStatusWord(raw);
  });

  Future<Uint8List> _sendWithUsimFallback(
    Adapter source,
    Uint8List apdu,
  ) async {
    // Select USIM application first so PIN1 (0x01) resolves reliably on eUICC & USIM cards.
    try {
      await source.sendRawApdu(_selectUsimAidPrefix);
    } catch (_) {
      // Some legacy GSM SIMs accept VERIFY directly under MF without USIM ADF.
    }
    return source.sendRawApdu(apdu);
  }

  Future<SimPinStatus> _execute(
    Adapter adapter,
    Reader reader,
    Future<SimPinStatus> Function() action,
  ) async {
    if (!supportsReader(reader, adapter: adapter)) {
      return const SimPinStatus(
        state: SimPinState.unsupported,
        message: 'SIM PIN management requires an external USB CCID or BLE reader.',
      );
    }
    return adapter.runExclusive(() async {
      final source = reader.source;
      if (source.connectedReader?.id != reader.id) {
        await adapter.connect(reader);
      }
      return action();
    });
  }

  // Optional local PIN memory keyed by ICCID hash (stored locally, never logged).
  static String _storageKey(String iccid) =>
      'sim.pin.remembered.${sha256.convert(utf8.encode(iccid.trim()))}';

  static Future<void> saveRememberedPin(String iccid, String pin) async {
    if (iccid.trim().isEmpty || !isValidPin(pin)) return;
    final prefs = await SharedPreferences.getInstance();
    final key = _storageKey(iccid);
    final mask = sha256.convert(utf8.encode('esim-matrix:$key')).bytes;
    final encoded = Uint8List.fromList(
      List.generate(pin.length, (i) => pin.codeUnitAt(i) ^ mask[i % mask.length]),
    );
    await prefs.setString(key, base64Encode(encoded));
  }

  static Future<String?> loadRememberedPin(String iccid) async {
    if (iccid.trim().isEmpty) return null;
    final prefs = await SharedPreferences.getInstance();
    final key = _storageKey(iccid);
    final raw = prefs.getString(key);
    if (raw == null || raw.isEmpty) return null;
    try {
      final bytes = base64Decode(raw);
      final mask = sha256.convert(utf8.encode('esim-matrix:$key')).bytes;
      final chars = List.generate(
        bytes.length,
        (i) => bytes[i] ^ mask[i % mask.length],
      );
      final pin = String.fromCharCodes(chars);
      return isValidPin(pin) ? pin : null;
    } catch (_) {
      return null;
    }
  }

  static Future<void> clearRememberedPin(String iccid) async {
    if (iccid.trim().isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_storageKey(iccid));
  }
}
