import 'dart:convert';
import 'dart:math' as math;

import '../inventory/calendar_date.dart';
import 'inventory_models.dart';
import 'product_details_patch.dart';

class MealPlan {
  const MealPlan._(this.dish, this.ingredients, {this.meals = const []});

  final String dish;
  final List<MealIngredient> ingredients;
  final List<({DateTime day, MealPlan plan})> meals;
  static const maxIngredients = 24;
  static const maxQuantity = 9999;

  static MealPlan parse(Object? raw) {
    if (raw is Map && raw.containsKey('meals')) {
      final values = raw['meals'];
      if (raw.keys.any((key) => key != 'dish' && key != 'meals') ||
          values is! List ||
          values.length < 2 ||
          values.length > 14) {
        throw const FormatException('多日菜单须包含 2–14 餐。');
      }
      final meals = <({DateTime day, MealPlan plan})>[];
      for (final value in values) {
        if (value is! Map ||
            value['date'] is! String ||
            value.keys.any(
              (key) => !const {'date', 'dish', 'ingredients'}.contains(key),
            )) {
          throw const FormatException('每餐须提供日期、菜名和食材。');
        }
        meals.add((
          day: CalendarDate.decode(value['date'] as String),
          plan: parse({
            'dish': value['dish'],
            'ingredients': value['ingredients'],
          }),
        ));
      }
      // Ties retain the menu order supplied by the model.
      final ordered =
          meals.indexed.toList()..sort((a, b) {
            final day = a.$2.day.compareTo(b.$2.day);
            return day == 0 ? a.$1.compareTo(b.$1) : day;
          });
      return MealPlan._(
        _text(raw['dish'], 100),
        const [],
        meals: List.unmodifiable(ordered.map((entry) => entry.$2)),
      );
    }
    final values = raw is Map ? raw['ingredients'] : null;
    if (raw is! Map ||
        raw.keys.any((key) => key != 'dish' && key != 'ingredients') ||
        values is! List ||
        values.isEmpty ||
        values.length > maxIngredients) {
      throw const FormatException('食材清单格式无效，请重试。');
    }
    final ingredients = values.map(MealIngredient.parse).toList();
    final unmatchedNames =
        ingredients
            .where((item) => item.productId == null)
            .map((item) => _key(item.name))
            .toList();
    final productIds = ingredients.map((item) => item.productId).nonNulls;
    if (unmatchedNames.toSet().length != unmatchedNames.length ||
        productIds.toSet().length != productIds.length) {
      throw const FormatException('食材清单包含重复项目，请重试。');
    }
    return MealPlan._(_text(raw['dish'], 100), List.unmodifiable(ingredients));
  }

  static MealPlan restock(
    Iterable<({String id, String name, int quantity, int consumed})> items,
  ) => MealPlan._('未来 7 天补货', [
    for (final item in items)
      MealIngredient._(
        item.name,
        '近 30 天消耗 ${item.consumed} 件',
        item.quantity,
        item.id,
      ),
  ]);

  Map<String, Object?> toJson() => {
    'dish': dish,
    if (meals.isEmpty)
      'ingredients': [for (final ingredient in ingredients) ingredient.toJson()]
    else
      'meals': [
        for (final meal in meals)
          {'date': CalendarDate.encode(meal.day), ...meal.plan.toJson()},
      ],
  };

  MealAssessment assess(
    List<InventoryItem> inventory,
    List<ShoppingEntry> shopping, {
    DateTime? today,
  }) {
    if (meals.isNotEmpty) return _assessMenu(inventory, shopping, today);
    final matches = [
      for (final ingredient in ingredients)
        inventory
            .where(
              (item) =>
                  ingredient.productId != null
                      ? item.id == ingredient.productId
                      : _key(item.name) == _key(ingredient.name),
            )
            .toList(),
    ];
    final productUseCount = <String, int>{};
    final pendingNameUses = <String, int>{};
    for (var index = 0; index < matches.length; index++) {
      final candidates = matches[index];
      final names = {_key(ingredients[index].name)};
      if (candidates.length == 1) {
        productUseCount.update(
          candidates.single.id,
          (count) => count + 1,
          ifAbsent: () => 1,
        );
        names.add(_key(candidates.single.name));
      }
      for (final name in names) {
        pendingNameUses.update(name, (count) => count + 1, ifAbsent: () => 1);
      }
    }
    final lines = <MealStockLine>[];
    for (var i = 0; i < ingredients.length; i++) {
      final ingredient = ingredients[i];
      final candidates = matches[i];
      final product = candidates.length == 1 ? candidates.single : null;
      final ambiguous =
          candidates.length > 1 ||
          (ingredient.productId != null && product == null) ||
          (product != null && productUseCount[product.id] != 1);
      final pending =
          shopping
              .where(
                (entry) =>
                    !entry.isCompleted &&
                    (entry.productId != null &&
                            entry.productId == product?.id ||
                        entry.productId == null &&
                            (_key(entry.itemName) == _key(ingredient.name) ||
                                product != null &&
                                    _key(entry.itemName) ==
                                        _key(product.name))),
              )
              .toList()
            ..sort((left, right) => left.id.compareTo(right.id));
      final ambiguousPending = pending.any(
        (entry) =>
            entry.productId == null &&
            (pendingNameUses[_key(entry.itemName)] ?? 0) > 1,
      );
      lines.add(
        MealStockLine(
          ingredient: ingredient,
          product: product,
          available: ambiguous ? null : product?.availableQuantity ?? 0,
          pending: pending.fold(0, (sum, entry) => sum + entry.targetQuantity),
          needsReview:
              ambiguous ||
              ambiguousPending ||
              ingredient.quantity == null ||
              (product != null && product.unit != '件'),
          pendingEntries: pending,
        ),
      );
    }
    return MealAssessment(dish, lines, inventory: inventory);
  }

  MealAssessment _assessMenu(
    List<InventoryItem> inventory,
    List<ShoppingEntry> shopping,
    DateTime? today,
  ) {
    final firstDay =
        today ?? inventory.firstOrNull?.calendarToday ?? CalendarDate.today();
    final start = CalendarDate.decode(CalendarDate.encode(firstDay));
    if (meals.first.day.isBefore(start) ||
        meals.last.day.isAfter(start.add(const Duration(days: 6)))) {
      throw const FormatException('请重新生成从今天起 7 天内的菜单。');
    }
    final ingredientsByKey = <String, List<MealIngredient>>{};
    final demands = <String, Map<DateTime, int>>{};
    for (final meal in meals) {
      final mealKeys = <String>{};
      for (final ingredient in meal.plan.ingredients) {
        final candidates = inventory.where(
          (item) => _key(item.name) == _key(ingredient.name),
        );
        final id =
            ingredient.productId ??
            (candidates.length == 1 ? candidates.single.id : null);
        final key = id == null ? 'name:${_key(ingredient.name)}' : 'id:$id';
        if (!mealKeys.add(key)) {
          throw const FormatException('同一餐里有重复食材，请重新生成菜单。');
        }
        ingredientsByKey
            .putIfAbsent(key, () => [])
            .add(
              MealIngredient._(
                ingredient.name,
                ingredient.amount,
                ingredient.quantity,
                id,
              ),
            );
        final daily = demands.putIfAbsent(key, () => {});
        daily.update(
          meal.day,
          (quantity) => quantity + (ingredient.quantity ?? 0),
          ifAbsent: () => ingredient.quantity ?? 0,
        );
      }
    }
    final merged = <MealIngredient>[];
    for (final items in ingredientsByKey.values) {
      final quantity = items.fold(0, (sum, item) => sum + (item.quantity ?? 0));
      if (quantity > maxQuantity) {
        throw const FormatException('菜单中有食材的合计用量超出上限。');
      }
      merged.add(
        MealIngredient._(
          items.first.name,
          items.map((item) => item.amount).toSet().join(' / '),
          items.any((item) => item.quantity == null) ? null : quantity,
          items.first.productId,
        ),
      );
    }
    final assessed = MealPlan._(dish, merged).assess(inventory, shopping);
    final allocations = <Object?>[];
    final lines = <MealStockLine>[];
    for (final (index, line) in assessed.lines.indexed) {
      final product = line.product;
      if (line.needsReview || product == null) {
        lines.add(line);
        continue;
      }
      final batches =
          product.activeBatches.toList()..sort((a, b) {
            final aDate =
                a.expiryDate == null
                    ? '9999-12-31'
                    : CalendarDate.encode(a.expiryDate!);
            final bDate =
                b.expiryDate == null
                    ? '9999-12-31'
                    : CalendarDate.encode(b.expiryDate!);
            final byDate = aDate.compareTo(bDate);
            return byDate == 0 ? a.id.compareTo(b.id) : byDate;
          });
      final stock = {
        for (final batch in batches) batch.id: batch.remainingQuantity,
      };
      var allocated = 0;
      for (final portion
          in demands[ingredientsByKey.keys.elementAt(index)]!.entries) {
        var remaining = portion.value;
        final day = CalendarDate.encode(portion.key);
        for (final batch in batches) {
          if (remaining == 0) break;
          if (batch.expiryDate != null &&
              CalendarDate.encode(batch.expiryDate!).compareTo(day) < 0) {
            continue;
          }
          final used = math.min(remaining, stock[batch.id]!);
          if (used == 0) continue;
          stock[batch.id] = stock[batch.id]! - used;
          remaining -= used;
          allocated += used;
          allocations.add([
            day,
            batch.id,
            used,
            batch.remainingQuantity,
            if (batch.expiryDate != null)
              CalendarDate.encode(batch.expiryDate!),
          ]);
        }
      }
      lines.add(
        MealStockLine(
          ingredient: line.ingredient,
          product: product,
          available: allocated,
          pending: line.pending,
          needsReview: false,
          pendingEntries: line.pendingEntries,
        ),
      );
    }
    return MealAssessment(
      dish,
      lines,
      menu: [
        for (final meal in meals)
          '${CalendarDate.encode(meal.day)} · ${meal.plan.dish}',
      ],
      allocations: allocations,
      inventory: inventory,
    );
  }

  static String _key(String name) => name.trim().toLowerCase();
  static String _text(Object? value, int maxLength) {
    if (value is! String ||
        value.trim().isEmpty ||
        value.runes.length > maxLength ||
        value.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
      throw const FormatException('食材名称或用量格式无效，请重试。');
    }
    return value.trim();
  }
}

class MealIngredient {
  const MealIngredient._(this.name, this.amount, this.quantity, this.productId);

  final String name;
  final String amount;
  final int? quantity;
  final String? productId;

  static MealIngredient parse(Object? raw) {
    if (raw is! Map ||
        raw.keys.any(
          (key) =>
              !const {'name', 'amount', 'quantity', 'productId'}.contains(key),
        )) {
      throw const FormatException('食材格式无效，请重试。');
    }
    final quantity = raw['quantity'];
    if (quantity != null &&
        (quantity is! int || quantity < 1 || quantity > MealPlan.maxQuantity)) {
      throw const FormatException('可采购数量必须为正整数件数。');
    }
    return MealIngredient._(
      MealPlan._text(raw['name'], 255),
      MealPlan._text(raw['amount'], 100),
      quantity as int?,
      raw['productId'] == null ? null : MealPlan._text(raw['productId'], 100),
    );
  }

  Map<String, Object?> toJson() => {
    'name': name,
    'amount': amount,
    if (quantity != null) 'quantity': quantity,
    if (productId != null) 'productId': productId,
  };
}

class MealStockLine {
  const MealStockLine({
    required this.ingredient,
    required this.product,
    required this.available,
    required this.pending,
    required this.needsReview,
    required this.pendingEntries,
  });

  final MealIngredient ingredient;
  final InventoryItem? product;
  final int? available;
  final int pending;
  final bool needsReview;
  final List<ShoppingEntry> pendingEntries;

  int get shortage =>
      needsReview ? 0 : math.max(0, ingredient.quantity! - available!);
  int get toBuy => math.max(0, shortage - pending);
  String get name => product?.name ?? ingredient.name;
  String get label =>
      name == ingredient.name ? name : '${ingredient.name}（库存：$name）';
}

class MealAssessment {
  const MealAssessment(
    this.dish,
    this.lines, {
    this.menu = const [],
    this.allocations = const [],
    List<InventoryItem> inventory = const [],
  }) : _inventory = inventory;

  final String dish;
  final List<MealStockLine> lines;
  final List<String> menu;
  final List<Object?> allocations;
  final List<InventoryItem> _inventory;
  Iterable<MealStockLine> get purchases =>
      lines.where((line) => line.toBuy > 0);

  String get fingerprint => jsonEncode([
    if (menu.isNotEmpty) [menu, allocations],
    for (final line in lines)
      [
        line.product?.id,
        if (line.product case final product?) ...[
          ProductDetailsPatch.snapshot(product),
          product.unit,
          for (final batch in product.batches)
            [batch.id, batch.remainingQuantity, batch.isDiscarded,
              batch.expiryDate?.toIso8601String()],
        ],
        line.name,
        line.available,
        line.needsReview,
        line.toBuy,
        for (final entry in line.pendingEntries)
          [entry.id, entry.productId, entry.targetQuantity,
            entry.itemName, entry.category, entry.reason],
      ],
  ]);

  static String purchaseDetails(InventoryItem? product, List<InventoryItem> inventory) {
    if (product == null) return '';
    final name = MealPlan._key(product.name);
    final others = inventory.where((item) =>
        item.id != product.id && MealPlan._key(item.name) == name);
    if (others.isEmpty) return '';
    final details = _purchaseProductDetails(product);
    final ambiguous = others.any((item) => _purchaseProductDetails(item) == details);
    return ambiguous ? '$details · 物品 ID ${product.id}' : details;
  }

  List<String> get purchaseLabels => purchases.map((line) {
    final details = purchaseDetails(line.product, _inventory);
    final title = '${line.name} × ${line.toBuy} 件';
    return details.isEmpty ? title : '$title\n$details';
  }).toList();

  String get purchaseReview => ['为「$dish」加入采购清单', ...purchaseLabels].join('\n');

  static String _purchaseProductDetails(InventoryItem product) {
    final batch = product.nearestDatedBatch;
    return [
      ...[
            product.brand,
            product.specification,
            product.location,
            product.category,
          ].nonNulls
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty),
      if (product.barcode case final barcode? when barcode.isNotEmpty)
        '条码 $barcode',
      '库存 ${product.totalStock} ${product.unit}',
      if (batch?.batchNo case final number? when number.isNotEmpty)
        '批次 $number',
      if (batch?.expiryDate case final expiry?)
        '最近到期 ${CalendarDate.encode(expiry)}',
    ].join(' · ');
  }

  String _restockLabel(MealStockLine line) {
    final details = purchaseDetails(line.product, _inventory);
    return _escape(details.isEmpty ? line.name : '${line.name}（$details）');
  }

  String get restockMarkdown => [
    '### ${_escape(dish)}',
    '用过去 30 天的消耗推算 7 天用量，并参考低库存阈值。已扣除可用库存和待购数量。',
    for (final line in purchases)
      '- ${_restockLabel(line)}：建议买 ${line.toBuy} 件，可用 ${line.available} 件，'
          '待购 ${line.pending} 件，${_escape(line.ingredient.amount)}',
    if (purchases.isEmpty) '现有采购清单已覆盖这些补货需求。',
  ].join('\n\n');

  String get markdown {
    final shortages = lines.where((line) => line.shortage > 0);
    final review = lines.where((line) => line.needsReview);
    final covered = lines.where(
      (line) => !line.needsReview && line.shortage == 0,
    );
    return [
      '### ${_escape(dish)}',
      if (menu.isNotEmpty) ...[
        for (final meal in menu) '- ${_escape(meal)}',
        '已按用餐日期分配有效批次，并合并待购数量。',
      ],
      if (shortages.isNotEmpty) ...[
        '**缺料清单**',
        for (final line in shortages)
          '- ${_escape(line.label)}：需 ${line.ingredient.quantity} 件，'
              '${line.product == null ? '库存未记录' : '可用 ${line.available} 件'}，缺 ${line.shortage} 件'
              '${line.pending > 0 ? '，已在采购清单 ${line.pending} 件' : ''}'
              '${line.toBuy > 0 ? '，还需买 ${line.toBuy} 件' : ''}',
      ],
      if (review.isNotEmpty) ...[
        '**需要核对**',
        for (final line in review)
          '- ${_escape(line.label)}：菜谱需 ${_escape(line.ingredient.amount)}，'
              '${line.available == null
                  ? '库存匹配不明确'
                  : line.product == null
                  ? '暂无同名库存记录'
                  : '库存有 ${line.available} ${_escape(line.product!.unit)}，请核对实际用量'}',
      ],
      if (covered.isNotEmpty)
        '**库存足够**\n${covered.map((line) => _escape(line.label)).join('、')}',
    ].join('\n\n');
  }

  static String _escape(String text) => text.replaceAllMapped(
    RegExp(r'[\\`*_{}\[\]<>#|]'),
    (match) => '\\${match[0]}',
  );
}
