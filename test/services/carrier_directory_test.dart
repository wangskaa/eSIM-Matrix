import 'package:flutter_test/flutter_test.dart';
import 'package:nlpa2/data/carrier_directory.dart';

void main() {
  group('CarrierDirectory', () {
    test('builds 3GPP TS 24.302 ePDG FQDN with 3-digit padded MNC', () {
      expect(
        CarrierDirectory.buildEpdgFqdn('234', '15'),
        'epdg.epc.mnc015.mcc234.pub.3gppnetwork.org',
      );
      expect(
        CarrierDirectory.buildEpdgFqdn('310', '260'),
        'epdg.epc.mnc260.mcc310.pub.3gppnetwork.org',
      );
      expect(CarrierDirectory.buildEpdgFqdn('23', '15'), isNull);
      expect(CarrierDirectory.buildEpdgFqdn('234', '1'), isNull);
      expect(CarrierDirectory.buildEpdgFqdn('234', 'abc'), isNull);
    });

    test('finds VOXI / Vodafone UK, Three UK, and 3HK offline', () {
      final voxi = CarrierDirectory.search('voxi');
      expect(voxi, isNotEmpty);
      expect(voxi.first.plmn, '23415');
      expect(
        voxi.first.epdgFqdn,
        'epdg.epc.mnc015.mcc234.pub.3gppnetwork.org',
      );

      final three = CarrierDirectory.search('23420');
      expect(three, isNotEmpty);
      expect(three.first.carrierName, 'Three UK');

      final hk = CarrierDirectory.search('sosim');
      expect(hk, isNotEmpty);
      expect(hk.first.plmn, '45403');
    });
  });
}
