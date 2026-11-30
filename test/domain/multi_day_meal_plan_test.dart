import 'package:flutter_test/flutter_test.dart';
import 'package:momo_box/domain/models/inventory_models.dart';
import 'package:momo_box/domain/models/meal_plan.dart';

void main() {
  final plan = MealPlan.parse({
    'dish': '两天的早餐',
    'meals': [
      {
        'date': '2026-11-30',
        'dish': '煎蛋',
        'ingredients': [
          {'name': '鸡蛋', 'amount': '2 个', 'quantity': 2, 'productId': 'eggs'},
        ],
      },
      {
        'date': '2026-12-01',
        'dish': '蒸蛋',
        'ingredients': [
          {'name': '鸡蛋', 'amount': '3 个', 'quantity': 3},
        ],
      },
    ],
  });
  InventoryBatch batch(String id, int quantity, DateTime? expiry) =>
      InventoryBatch(
        id: id,
        productId: 'eggs',
        batchNo: null,
        initialQuantity: quantity,
        remainingQuantity: quantity,
        isDiscarded: false,
        expiryDate: expiry,
        productionDate: null,
      );
  InventoryItem eggs(List<InventoryBatch> batches) => InventoryItem(
    id: 'eggs',
    name: '鸡蛋',
    category: '食品',
    brand: null,
    specification: null,
    barcode: null,
    location: null,
    unit: '件',
    lowStockThreshold: 0,
    batches: batches,
  );

  test('先用当天到期的批次，跨餐合并需求，过期的余量不算在下一天', () {
    final assessment = plan.assess(
      [
        eggs([
          batch('fresh', 2, null),
          batch('old', 4, DateTime.utc(2026, 11, 30)),
        ]),
      ],
      const [],
      today: DateTime(2026, 11, 30),
    );
    final result = assessment.purchases.single;
    expect(result.name, '鸡蛋');
    expect(result.available, 4);
    expect(result.toBuy, 1);
    expect(assessment.markdown, contains('2026-12-01 · 蒸蛋'));
    expect(assessment.allocations, [
      ['2026-11-30', 'old', 2, 4, '2026-11-30'],
      ['2026-12-01', 'fresh', 2, 2],
    ]);
    expect(MealPlan.parse(plan.toJson()).toJson(), plan.toJson());
  });

  test('旧菜单过了用餐日，执行采购前要求重新生成', () {
    expect(
      () => plan.assess([], [], today: DateTime(2026, 12, 1)),
      throwsFormatException,
    );
  });
}
