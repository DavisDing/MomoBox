// ISO 4217 List One, 2026-09-17. Codes with no minor unit are excluded.
const _codesByMinorDigits = [
  'BIF CLP DJF GNF ISK JPY KMF KRW PYG RWF UGX UYI VND VUV XAF XOF XPF',
  '',
  'AED AFN ALL AMD AOA ARS AUD AWG AZN BAM BBD BDT BMD BND BOB BOV BRL '
  'BSD BTN BWP BYN BZD CAD CDF CHE CHF CHW CNY COP COU CRC CUP CVE CZK '
  'DKK DOP DZD EGP ERN ETB EUR FJD FKP GBP GEL GHS GIP GMD GTQ GYD HKD '
  'HNL HTG HUF IDR ILS INR IRR JMD KES KGS KHR KPW KYD KZT LAK LBP LKR '
  'LRD LSL MAD MDL MGA MKD MMK MNT MOP MRU MUR MVR MWK MXN MXV MYR MZN '
  'NAD NGN NIO NOK NPR NZD PAB PEN PGK PHP PKR PLN QAR RON RSD RUB SAR '
  'SBD SCR SDG SEK SGD SHP SLE SOS SRD SSP STN SVC SYP SZL THB TJS TMT '
  'TOP TRY TTD TWD TZS UAH USD USN UYU UZS VED VES WST XAD XCD XCG YER '
  'ZAR ZMW ZWG',
  'BHD IQD JOD KWD LYD OMR TND',
  'CLF UYW',
];

const _minorFactors = [1, 10, 100, 1000, 10000];
const _maxMinor = 999999999;

final _minorDigits = {
  for (final (digits, codes) in _codesByMinorDigits.indexed)
    for (final code in codes.split(' '))
      if (code.isNotEmpty) code: digits,
};
final _amount = RegExp(r'^([0-9]{1,9})(?:\.([0-9]{1,4}))?$');

int? currencyMinorDigits(String code) => _minorDigits[code.trim().toUpperCase()];

int? parseMoney(String raw, String currency) {
  final digits = currencyMinorDigits(currency);
  final match = _amount.firstMatch(raw.trim());
  if (digits == null || match == null) return null;
  final fractional = match[2] ?? '';
  if (fractional.length > digits) return null;
  final minor =
      int.parse(match[1]!) * _minorFactors[digits] +
      (int.tryParse(fractional.padRight(digits, '0')) ?? 0);
  return minor <= _maxMinor ? minor : null;
}

String moneyText(Object? minor, Object? currency) {
  if (minor is! int || minor < 0 || minor > _maxMinor || currency is! String) {
    return '';
  }
  final digits = currencyMinorDigits(currency);
  if (digits == null) return '';
  if (digits == 0) return minor.toString();
  final factor = _minorFactors[digits];
  return '${minor ~/ factor}.${(minor % factor).toString().padLeft(digits, '0')}';
}
