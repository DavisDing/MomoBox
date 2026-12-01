import 'package:flutter_test/flutter_test.dart';
import 'package:momo_box/domain/models/currency_amount.dart';

void main() {
  test('currency amounts use exact minor units and round trip', () {
    for (final (code, major, minor) in [
      ('JPY', '120', 120),
      ('CNY', '1.20', 120),
      ('KWD', '0.120', 120),
      ('CLF', '0.0120', 120),
    ]) {
      expect(parseMoney(major, code), minor);
      expect(moneyText(minor, code), major);
    }
    expect(parseMoney(' 1.2 ', ' cny '), 120);
    expect(parseMoney('1', 'KWD'), 1000);
  });

  test('invalid currencies, excessive precision and overflow are rejected', () {
    expect(parseMoney('1', 'ZZZ'), isNull);
    expect(parseMoney('1.0', 'JPY'), isNull);
    expect(parseMoney('1.001', 'CNY'), isNull);
    expect(parseMoney('1e3', 'JPY'), isNull);
    expect(parseMoney('9999999.99', 'CNY'), 999999999);
    expect(parseMoney('10000000', 'CNY'), isNull);
    expect(moneyText(1, 'ZZZ'), isEmpty);
    expect(moneyText(1000000000, 'JPY'), isEmpty);
  });
}
