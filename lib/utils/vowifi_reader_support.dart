import '../adapter/euicc_adapter.dart';
import '../adapter/omapi/omapi_adapter.dart';
import '../settings/build_capabilities.dart';
import 'platform_adapter.dart';

/// Checks both the selected reader and the adapter that will execute its APDUs.
bool supportsVowifiReader(Reader? reader, {Adapter? adapter}) {
  if (reader == null) return false;
  final source = reader.source;
  final connectedSource = adapter?.connectedReader?.id == reader.id
      ? adapter?.connectedReader?.source
      : null;
  return BuildCapabilities.isVowifiReaderAvailable(
    isAndroid: PlatformX.isAndroid,
    isOmapi:
        source is OmapiAdapter ||
        adapter is OmapiAdapter ||
        connectedSource is OmapiAdapter,
    supportsRawApdu:
        source.supportsRawApdu &&
        (adapter?.supportsRawApdu ?? true) &&
        (connectedSource?.supportsRawApdu ?? true),
  );
}

void requireVowifiReader(Adapter adapter, Reader reader) {
  if (!supportsVowifiReader(reader, adapter: adapter)) {
    throw UnsupportedError(
      'VoWiFi requires a raw basic-channel reader; Android and OMAPI adapters are not supported.',
    );
  }
}

/// Checks whether [reader] (and its executing [adapter]) can drive the
/// embedded `mobilecore` VoWiFi engine on iOS or Android (external raw-APDU
/// USB CCID / BLE readers only; OMAPI internal SIM slots are always rejected).
bool supportsMobileVowifiReader(Reader? reader, {Adapter? adapter}) {
  if (reader == null) return false;
  final source = reader.source;
  final connectedSource = adapter?.connectedReader?.id == reader.id
      ? adapter?.connectedReader?.source
      : null;
  return BuildCapabilities.isMobileVowifiReaderAvailable(
    isOmapi:
        source is OmapiAdapter ||
        adapter is OmapiAdapter ||
        connectedSource is OmapiAdapter,
    supportsRawApdu:
        source.supportsRawApdu &&
        (adapter?.supportsRawApdu ?? true) &&
        (connectedSource?.supportsRawApdu ?? true),
  );
}

void requireMobileVowifiReader(Adapter adapter, Reader reader) {
  if (!supportsMobileVowifiReader(reader, adapter: adapter)) {
    throw UnsupportedError(
      'VoWiFi requires an external raw basic-channel reader (USB CCID or BLE); OMAPI internal SIM slots are not supported.',
    );
  }
}
