/// Public standard ITU E.212 MCC/MNC, APN, and 3GPP TS 24.302 ePDG directory
/// for offline reference and VoWiFi / keep-alive troubleshooting.
class CarrierReferenceEntry {
  const CarrierReferenceEntry({
    required this.country,
    required this.countryCode,
    required this.mcc,
    required this.mnc,
    required this.carrierName,
    this.brands = const [],
    required this.apn,
    this.epdgOverride,
    this.vowifiNotes,
    this.keepaliveHint,
  });

  final String country;
  final String countryCode;
  final String mcc;
  final String mnc;
  final String carrierName;
  final List<String> brands;
  final String apn;
  final String? epdgOverride;
  final String? vowifiNotes;
  final String? keepaliveHint;

  String get plmn => '$mcc$mnc';

  String get epdgFqdn =>
      epdgOverride ?? CarrierDirectory.buildEpdgFqdn(mcc, mnc) ?? '';
}

class CarrierDirectory {
  const CarrierDirectory._();

  /// Builds the standard 3GPP TS 24.302 Home Operator ePDG FQDN:
  /// `epdg.epc.mnc<3-digit>.mcc<3-digit>.pub.3gppnetwork.org`.
  static String? buildEpdgFqdn(String mcc, String mnc) {
    final cleanMcc = mcc.trim();
    final cleanMnc = mnc.trim();
    if (!RegExp(r'^\d{3}$').hasMatch(cleanMcc)) return null;
    if (!RegExp(r'^\d{2,3}$').hasMatch(cleanMnc)) return null;
    final paddedMnc = cleanMnc.padLeft(3, '0');
    return 'epdg.epc.mnc$paddedMnc.mcc$cleanMcc.pub.3gppnetwork.org';
  }

  static const List<CarrierReferenceEntry> entries = [
    CarrierReferenceEntry(
      country: 'United Kingdom',
      countryCode: 'GB',
      mcc: '234',
      mnc: '15',
      carrierName: 'Vodafone UK',
      brands: ['VOXI', 'Talkmobile', 'Lebara UK'],
      apn: 'pp.vodafone.co.uk',
      vowifiNotes: '支持直连 Wi-Fi 拉起 VoWiFi（VOXI 通常无需代理即可海外激活与收发短信）。',
      keepaliveHint: '建议每 180 天产生一次计费活动（发短信/通话/充值）。',
    ),
    CarrierReferenceEntry(
      country: 'United Kingdom',
      countryCode: 'GB',
      mcc: '234',
      mnc: '20',
      carrierName: 'Three UK',
      brands: ['3UK', 'SMARTY', 'iD Mobile'],
      apn: 'three.co.uk',
      vowifiNotes: '支持 VoWiFi（常可直连拉起），支持海外收发短信与语音。',
      keepaliveHint: 'Pay As You Go 建议每 180 天产生一次计费事件或充值。',
    ),
    CarrierReferenceEntry(
      country: 'United Kingdom',
      countryCode: 'GB',
      mcc: '234',
      mnc: '10',
      carrierName: 'O2 UK',
      brands: ['giffgaff', 'Tesco Mobile', 'Sky Mobile'],
      apn: 'giffgaff.com / mobile.o2.co.uk',
      vowifiNotes: 'O2 合约/部分 MVNO 支持 VoWiFi；giffgaff 漫游短信通常免费接收。',
      keepaliveHint: 'giffgaff 每 180 天需发 1 条短信、拨打一次电话或产生流量/充值。',
    ),
    CarrierReferenceEntry(
      country: 'United Kingdom',
      countryCode: 'GB',
      mcc: '234',
      mnc: '30',
      carrierName: 'EE UK',
      brands: ['EE', '1pMobile', 'CMLink UK'],
      apn: 'everywhere',
      vowifiNotes: 'EE 原生支持 VoWiFi，需账户侧已启用 Wi-Fi Calling。',
      keepaliveHint: '预付费卡建议每 120–180 天充值或产生计费事件。',
    ),
    CarrierReferenceEntry(
      country: 'Hong Kong',
      countryCode: 'HK',
      mcc: '454',
      mnc: '03',
      carrierName: '3 Hong Kong',
      brands: ['3HK', 'SoSIM', '3DIY'],
      apn: 'mobile.three.com.hk',
      vowifiNotes: '3HK / SoSIM 可通过香港 IP 或直连测试 VoWiFi，支持漫游收短信。',
      keepaliveHint: '按储值卡有效期或年度流量包续期延长有效期。',
    ),
    CarrierReferenceEntry(
      country: 'Hong Kong',
      countryCode: 'HK',
      mcc: '454',
      mnc: '12',
      carrierName: 'China Mobile HK',
      brands: ['CMHK', 'MySim'],
      apn: 'cmhk',
      vowifiNotes: '部分套餐支持 VoWiFi，建议先在 App 内确认开启 Wi-Fi 通话服务。',
      keepaliveHint: '储值卡按每次充值延长 180/365 天有效期。',
    ),
    CarrierReferenceEntry(
      country: 'Hong Kong',
      countryCode: 'HK',
      mcc: '454',
      mnc: '00',
      carrierName: 'CSL / 1O1O',
      brands: ['ClubSIM', 'Hemat', 'CSL'],
      apn: 'mobile',
      vowifiNotes: 'ClubSIM 支持海外免费收短信，部分套餐支持 VoWiFi。',
      keepaliveHint: 'ClubSIM 每年购买 6 HKD 短信组合可续期 365 天。',
    ),
    CarrierReferenceEntry(
      country: 'Hong Kong',
      countryCode: 'HK',
      mcc: '454',
      mnc: '07',
      carrierName: 'China Unicom HK',
      brands: ['CUniq HK', '联通香港'],
      apn: '3gnet',
      keepaliveHint: '按套餐/月费自动续期，注意余额充足。',
    ),
    CarrierReferenceEntry(
      country: 'Hong Kong',
      countryCode: 'HK',
      mcc: '454',
      mnc: '06',
      carrierName: 'SmarTone HK',
      brands: ['SmarTone', 'Birdie'],
      apn: 'SmarTone',
      keepaliveHint: '按储值卡或月费计划续期。',
    ),
    CarrierReferenceEntry(
      country: 'United States',
      countryCode: 'US',
      mcc: '310',
      mnc: '260',
      carrierName: 'T-Mobile US',
      brands: ['Ultra Mobile Paygo', 'Mint Mobile', 'Tello', 'Google Fi'],
      apn: 'fast.t-mobile.com',
      vowifiNotes: 'T-Mobile / Ultra Paygo / Tello 依赖 VoWiFi 进行海外短信与语音；需填 E911 地址，必要时走美国 SOCKS5 代理。',
      keepaliveHint: 'Ultra Paygo 每月 \$3 自动续费；Tello 按月租扣款。',
    ),
    CarrierReferenceEntry(
      country: 'United States',
      countryCode: 'US',
      mcc: '310',
      mnc: '410',
      carrierName: 'AT&T US',
      brands: ['AT&T Prepaid', 'Red Pocket GSMA', 'Cricket'],
      apn: 'NXTGENPHONE',
      vowifiNotes: '部分地区需使用美国节点 SOCKS5 代理连接 ePDG。',
      keepaliveHint: '按预付费套餐周期续费。',
    ),
    CarrierReferenceEntry(
      country: 'United States',
      countryCode: 'US',
      mcc: '311',
      mnc: '480',
      carrierName: 'Verizon Wireless',
      brands: ['Verizon', 'Visible', 'US Mobile Warp'],
      apn: 'vzwinternet',
      vowifiNotes: '支持 VoWiFi（激活前一般需已启用 Wi-Fi Calling 与 E911）。',
      keepaliveHint: '按月费套餐续费。',
    ),
    CarrierReferenceEntry(
      country: 'Japan',
      countryCode: 'JP',
      mcc: '440',
      mnc: '10',
      carrierName: 'NTT Docomo',
      brands: ['Docomo', 'ahamo', 'IIJmio', 'Hanacell'],
      apn: 'spmode.ne.jp',
      keepaliveHint: 'Hanacell 按年维护费续期；常规卡按月租扣款。',
    ),
    CarrierReferenceEntry(
      country: 'Japan',
      countryCode: 'JP',
      mcc: '440',
      mnc: '20',
      carrierName: 'SoftBank',
      brands: ['SoftBank', 'Y!mobile', 'LINEMO'],
      apn: 'plus.4g',
    ),
    CarrierReferenceEntry(
      country: 'Japan',
      countryCode: 'JP',
      mcc: '440',
      mnc: '50',
      carrierName: 'KDDI au',
      brands: ['au', 'povo 2.0', 'UQ mobile'],
      apn: 'au.au-net.ne.jp',
      keepaliveHint: 'povo 2.0 需每 180 天至少购买一次付费 Topping 防止停号。',
    ),
    CarrierReferenceEntry(
      country: 'Japan',
      countryCode: 'JP',
      mcc: '440',
      mnc: '11',
      carrierName: 'Rakuten Mobile',
      brands: ['Rakuten'],
      apn: 'rakuten.jp',
    ),
    CarrierReferenceEntry(
      country: 'Singapore',
      countryCode: 'SG',
      mcc: '525',
      mnc: '01',
      carrierName: 'Singtel',
      brands: ['Singtel', 'GOMO'],
      apn: 'e-ideas',
      keepaliveHint: 'hi! 预付费卡可通过充值延期。',
    ),
    CarrierReferenceEntry(
      country: 'Singapore',
      countryCode: 'SG',
      mcc: '525',
      mnc: '05',
      carrierName: 'StarHub',
      brands: ['StarHub', 'giga!'],
      apn: 'shwap',
    ),
    CarrierReferenceEntry(
      country: 'Singapore',
      countryCode: 'SG',
      mcc: '525',
      mnc: '10',
      carrierName: 'SIMBA Telecom',
      brands: ['SIMBA', 'TPG SG'],
      apn: 'tpg',
    ),
    CarrierReferenceEntry(
      country: 'Taiwan',
      countryCode: 'TW',
      mcc: '466',
      mnc: '92',
      carrierName: 'Chunghwa Telecom',
      brands: ['中华电信'],
      apn: 'internet',
      vowifiNotes: '支持 VoWiFi（需开卡后向客服确认开通 Wi-Fi 通话）。',
    ),
    CarrierReferenceEntry(
      country: 'Macau',
      countryCode: 'MO',
      mcc: '455',
      mnc: '01',
      carrierName: 'CTM Macau',
      brands: ['CTM Chill', '澳门电讯'],
      apn: 'ctm-mobile',
      keepaliveHint: '预付费卡按充值延长有效期（常见 180 天）。',
    ),
    CarrierReferenceEntry(
      country: 'Thailand',
      countryCode: 'TH',
      mcc: '520',
      mnc: '03',
      carrierName: 'AIS Thailand',
      brands: ['AIS', 'SIM2Fly'],
      apn: 'internet',
      vowifiNotes: 'AIS 支持 VoWiFi，可通过 *399*1# 或 myAIS 开启。',
      keepaliveHint: '每次小额充值（如 10–20 THB）可顺延 30 天（最多累计 365 天）。',
    ),
    CarrierReferenceEntry(
      country: 'Thailand',
      countryCode: 'TH',
      mcc: '520',
      mnc: '04',
      carrierName: 'TrueMove H',
      brands: ['TrueMove', 'dtac'],
      apn: 'internet',
      keepaliveHint: '支持充值或积分兑换延期。',
    ),
    CarrierReferenceEntry(
      country: 'Australia',
      countryCode: 'AU',
      mcc: '505',
      mnc: '01',
      carrierName: 'Telstra',
      brands: ['Telstra', 'Boost Mobile AU'],
      apn: 'telstra.wap',
      vowifiNotes: '支持 VoWiFi，部分漫游套餐支持 365 天保号。',
    ),
    CarrierReferenceEntry(
      country: 'Australia',
      countryCode: 'AU',
      mcc: '505',
      mnc: '02',
      carrierName: 'Optus',
      brands: ['Optus', 'amaysim'],
      apn: 'yesinternet',
      keepaliveHint: 'amaysim PAYG 常见 365 天有效（需按政策充值续期）。',
    ),
    CarrierReferenceEntry(
      country: 'Canada',
      countryCode: 'CA',
      mcc: '302',
      mnc: '490',
      carrierName: 'Freedom Mobile',
      brands: ['Freedom Mobile'],
      apn: 'internet.freedommobile.ca',
      vowifiNotes: '支持海外 VoWiFi，Wi-Fi 通话按加拿大本地计费。',
    ),
    CarrierReferenceEntry(
      country: 'Germany',
      countryCode: 'DE',
      mcc: '262',
      mnc: '01',
      carrierName: 'Telekom Deutschland',
      brands: ['Telekom', 'congstar', 'fraenk'],
      apn: 'internet.v6.telekom',
      vowifiNotes: '支持 WLAN Call (VoWiFi)。',
    ),
    CarrierReferenceEntry(
      country: 'Germany',
      countryCode: 'DE',
      mcc: '262',
      mnc: '02',
      carrierName: 'Vodafone Germany',
      brands: ['Vodafone DE', 'CallYa', 'SIMon'],
      apn: 'web.vodafone.de',
    ),
    CarrierReferenceEntry(
      country: 'France',
      countryCode: 'FR',
      mcc: '208',
      mnc: '01',
      carrierName: 'Orange France',
      brands: ['Orange', 'Sosh'],
      apn: 'orange',
      vowifiNotes: '支持 Appels Wi-Fi (VoWiFi)。',
    ),
    CarrierReferenceEntry(
      country: 'Estonia',
      countryCode: 'EE',
      mcc: '248',
      mnc: '01',
      carrierName: 'Telia / Eskimo / Travel eSIM',
      brands: ['Telia EE', 'Super'],
      apn: 'internet.emt.ee',
    ),
  ];

  static List<CarrierReferenceEntry> search(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return entries;
    return entries.where((e) {
      return e.country.toLowerCase().contains(q) ||
          e.countryCode.toLowerCase().contains(q) ||
          e.mcc.contains(q) ||
          e.mnc.contains(q) ||
          e.plmn.contains(q) ||
          '${e.mcc}/${e.mnc}'.contains(q) ||
          e.carrierName.toLowerCase().contains(q) ||
          e.apn.toLowerCase().contains(q) ||
          e.epdgFqdn.toLowerCase().contains(q) ||
          e.brands.any((b) => b.toLowerCase().contains(q));
    }).toList();
  }
}
