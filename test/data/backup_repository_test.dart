import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:momo_box/core/database/app_database.dart';
import 'package:momo_box/data/repositories/backup_repository.dart';
import 'package:momo_box/data/repositories/inventory_repository.dart';
import 'package:momo_box/data/repositories/reminder_repository.dart';
import 'package:momo_box/data/repositories/settings_repository.dart';
import 'package:momo_box/domain/models/inventory_models.dart';

Map<String, Object?> validProduct() => {
      'id': 'product-1',
      'name': '维生素 C',
      'category': '药品保健',
      'brand': null,
      'specification': null,
      'barcode': null,
      'location': null,
      'unit': '件',
      'low_stock_threshold': 1,
      'created_at': '2026-09-02T08:00:00.000',
      'updated_at': '2026-09-02T08:00:00.000',
    };

Map<String, Object?> batchForUnknownProduct() => {
      'id': 'batch-1',
      'product_id': 'missing-product',
      'batch_no': 'B-001',
      'production_date': null,
      'expiry_date': null,
      'date_source': 'manual',
      'date_precision': 'day',
      'initial_quantity': 1,
      'remaining_quantity': 1,
      'is_opened': false,
      'is_discarded': false,
      'created_at': '2026-09-02T08:00:00.000',
      'updated_at': '2026-09-02T08:00:00.000',
    };

Map<String, Object?> backupWithInvalidReference() => {
      'format': 'momobox-backup',
      'version': 1,
      'products': [validProduct()],
      'batches': [batchForUnknownProduct()],
      'stock_movements': [],
      'shopping_entries': [],
      'settings': [],
    };

void main() {
  late AppDatabase database;
  late BackupRepository repository;
  final extraDatabases = <AppDatabase>[];

  setUp(() {
    database = AppDatabase.forTesting(NativeDatabase.memory());
    repository = BackupRepository(database);
  });

  tearDown(() async {
    await database.close();
    for (final extraDatabase in extraDatabases) {
      await extraDatabase.close();
    }
    extraDatabases.clear();
  });

  test('新导入已删除商品不能带有余量的活动批次，重复父项以本机状态为准', () async {
    final incoming = backupWithInvalidReference()
      ..['products'] = [{...validProduct(), 'deleted_at': '2026-10-23T00:00:00Z'}]
      ..['batches'] = [{...batchForUnknownProduct(), 'product_id': 'product-1'}];
    await expectLater(repository.importJson(jsonEncode(incoming)),
      throwsA(isA<BackupImportException>()));
    expect(await database.select(database.products).get(), isEmpty);
    expect(await database.select(database.productBatches).get(), isEmpty);

    await repository.importJson(jsonEncode(backupWithInvalidReference()..['batches'] = []));
    final report = await repository.importJson(jsonEncode(incoming));
    expect(report.imported, 1);
    expect(report.skipped, 1);
    expect((await database.select(database.products).getSingle()).deletedAt, isNull);
    expect((await InventoryRepository(database).loadInventory()).single.totalStock, 1);
  });

  test('导出保留事件时刻和批次日历日期', () async {
    final incoming = backupWithInvalidReference()
      ..['batches'] = [{
        ...batchForUnknownProduct(), 'product_id': 'product-1',
        'production_date': '2028-02-29', 'expiry_date': '2028-03-31',
      }]
      ..['stock_movements'] = [{
        'id': 'm1', 'product_id': 'product-1', 'batch_id': 'batch-1',
        'type': 'restock', 'quantity': 1, 'created_at': '2028-03-01T00:30:00+08:00',
      }];
    await repository.importJson(jsonEncode(incoming));
    final exported = jsonDecode(await repository.exportJson()) as Map;
    expect(exported['exported_at'], endsWith('Z'));
    expect((exported['stock_movements'] as List).single['created_at'], '2028-02-29T16:30:00.000Z');
    final batch = (exported['batches'] as List).single;
    expect(batch['production_date'], '2028-02-29');
    expect(batch['expiry_date'], '2028-03-31');
  });

  test('本机墓碑父商品的新有余量批次拒绝整笔导入，且不复活父商品', () async {
    final local = backupWithInvalidReference()..['batches'] = [];
    await repository.importJson(jsonEncode(local));
    await InventoryRepository(database).applyRemoteProductDelete(
      productId: 'product-1', version: 1, deletedAt: DateTime.now());
    final incoming = backupWithInvalidReference()
      ..['products'] = [validProduct(), {...validProduct(), 'id': 'unrelated-product'}]
      ..['batches'] = [{...batchForUnknownProduct(), 'product_id': 'product-1'}];
    await expectLater(repository.importJson(jsonEncode(incoming)),
      throwsA(isA<BackupImportException>().having((error) => error.failures.single.message,
        'failure', contains('已在本机删除'))));
    final products = await database.select(database.products).get();
    expect(products, hasLength(1));
    expect(products.single.deletedAt, isNotNull);
    expect(await database.select(database.productBatches).get(), isEmpty);
  });

  for (final kind in ['deleted', 'discarded', 'used_up']) {
    test('本机墓碑父商品仍允许合法历史批次 $kind', () async {
      await repository.importJson(jsonEncode(backupWithInvalidReference()..['batches'] = []));
      await InventoryRepository(database).applyRemoteProductDelete(
        productId: 'product-1', version: 1, deletedAt: DateTime.now());
      final incoming = backupWithInvalidReference()..['batches'] = [{
        ...batchForUnknownProduct(), 'product_id': 'product-1',
        'remaining_quantity': kind == 'deleted' ? 1 : 0,
        'is_discarded': kind == 'discarded',
        if (kind == 'deleted') 'deleted_at': '2026-10-23T00:00:00.000Z',
      }];
      final report = await repository.importJson(jsonEncode(incoming));
      expect(report.imported, 1);
      expect(report.skipped, 1);
      expect((await database.select(database.products).getSingle()).deletedAt, isNotNull);
    });
  }

  test('旧手机 AI 主副服务配置不会经备份恢复', () async {
    final settings = SettingsRepository(database);
    final values = {
      'ai_api_endpoint': 'https://example.invalid/v1',
      'ai_model': 'primary-model',
      'ai_secondary_endpoint': '',
      'ai_secondary_model': '',
      'ai_fallback_endpoint': '',
      'ai_fallback_model': '',
      'ai_secondary_profile_id': '',
      'ai_fallback_profile_id': '',
    };
    for (final entry in values.entries) {
      await settings.setValue(entry.key, entry.value);
    }
    final target = AppDatabase.forTesting(NativeDatabase.memory());
    extraDatabases.add(target);
    final restore = BackupRepository(target);
    final backup = await repository.exportJson();
    final report = await restore.importJson(backup);
    expect(report.imported, 0);
    final rows = await target.select(target.appSettings).get();
    expect(rows, isEmpty);
    final repeated = await restore.importJson(backup);
    expect(repeated.imported, 0);
    expect(repeated.skipped, 0);
  });

  for (final matchesLocalBatch in [false, true]) {
    test('重复批次保留本地商品关系：新流水匹配本地=$matchesLocalBatch', () async {
      final local = backupWithInvalidReference()
        ..['batches'] = [{...batchForUnknownProduct(), 'product_id': 'product-1'}];
      await repository.importJson(jsonEncode(local));
      final incoming = backupWithInvalidReference()
        ..['products'] = [{...validProduct(), 'id': 'product-2'}]
        ..['batches'] = [{...batchForUnknownProduct(), 'product_id': 'product-2'}]
        ..['stock_movements'] = [
          {
            'id': 'movement-new',
            'product_id': matchesLocalBatch ? 'product-1' : 'product-2',
            'batch_id': 'batch-1',
            'type': 'intake',
            'quantity': 1,
            'note': null,
            'created_at': '2026-09-15T00:00:00.000',
          },
        ];
      if (matchesLocalBatch) {
        final report = await repository.importJson(jsonEncode(incoming));
        expect(report.imported, 2);
        expect(report.skipped, 1);
        final movement = await database.select(database.stockMovements).getSingle();
        expect(movement.productId, 'product-1');
      } else {
        await expectLater(
          repository.importJson(jsonEncode(incoming)),
          throwsA(isA<BackupImportException>()),
        );
        expect(await database.select(database.stockMovements).get(), isEmpty);
        expect(await database.select(database.products).get(), hasLength(1));
      }
      final batch = await database.select(database.productBatches).getSingle();
      expect(batch.productId, 'product-1');
    });
  }

  test('跳过的批次、流水和采购记录不参与新引用校验', () async {
    final inventory = InventoryRepository(database);
    await inventory.createProductWithBatch(const IntakeDraft(
      name: '本地物品', category: '其他物品', quantity: 1,
    ));
    await database.into(database.shoppingEntries).insert(ShoppingEntriesCompanion.insert(
      id: 'shopping-existing', itemName: '本地采购项',
      createdAt: DateTime(2026, 9, 15), updatedAt: DateTime(2026, 9, 15),
    ));
    final backup = jsonDecode(await repository.exportJson()) as Map<String, dynamic>;
    for (final row in backup['batches'] as List) {
      (row as Map<String, dynamic>)['product_id'] = 'missing-product';
    }
    for (final row in backup['stock_movements'] as List) {
      (row as Map<String, dynamic>)['product_id'] = 'missing-product';
      row['batch_id'] = 'missing-batch';
    }
    for (final row in backup['shopping_entries'] as List) {
      (row as Map<String, dynamic>)['product_id'] = 'missing-product';
    }
    final report = await repository.importJson(jsonEncode(backup));
    expect(report.imported, 0);
    expect(report.skipped, 4);
  });

  test('引用不存在时返回带 section/index/message 的失败明细并保持空库', () async {
    try {
      await repository.importJson(jsonEncode(backupWithInvalidReference()));
      fail('应拒绝不存在的商品引用');
    } on BackupImportException catch (error) {
      expect(error.failures, hasLength(1));
      expect(error.failures.single.section, 'batches');
      expect(error.failures.single.index, 1);
      expect(error.failures.single.message, contains('missing-product'));
    }

    expect(await database.select(database.products).get(), isEmpty);
    expect(await database.select(database.productBatches).get(), isEmpty);
  });

  test('后续数据段格式错误时不会写入前面已经解析成功的记录', () async {
    final backup = backupWithInvalidReference()
      ..['batches'] = []
      ..['products'] = [validProduct()]
      ..['settings'] = [
        {
          'key': 'broken',
          'value': 123,
          'updated_at': '2026-09-20T00:00:00.000',
        },
      ];

    await expectLater(
      repository.importJson(jsonEncode(backup)),
      throwsA(isA<BackupImportException>()),
    );
    expect(await database.select(database.products).get(), isEmpty);
    expect(await database.select(database.appSettings).get(), isEmpty);
  });

  test('再次导入相同备份时按各表主键跳过，不覆盖本地记录', () async {
    final backup = backupWithInvalidReference()
      ..['batches'] = []
      ..['settings'] = [
        {
          'key': 'preserved',
          'value': 'from-backup',
          'updated_at': '2026-09-20T00:00:00.000',
        },
      ];
    final first = await repository.importJson(jsonEncode(backup));
    expect(first.imported, 2);
    expect(first.skipped, 0);

    await (database.update(database.products)
          ..where((row) => row.id.equals('product-1')))
        .write(const ProductsCompanion(name: Value('本地修改')));
    final second = await repository.importJson(jsonEncode(backup));

    expect(second.imported, 0);
    expect(second.skipped, 2);
    expect((await database.select(database.products).getSingle()).name, '本地修改');
    expect((await database.select(database.appSettings).getSingle()).value, 'from-backup');
  });

  test('导入既有商品的新批次会触发库存流刷新', () async {
    final inventory = InventoryRepository(database);
    await inventory.createProductWithBatch(
      const IntakeDraft(
        name: '监听测试物品',
        category: '其他物品',
        quantity: 1,
      ),
    );

    final initialEmission = Completer<List<InventoryItem>>();
    final updatedEmission = Completer<List<InventoryItem>>();
    final subscription = inventory.watchInventory().listen((items) {
      if (!initialEmission.isCompleted) {
        initialEmission.complete(items);
      } else if (!updatedEmission.isCompleted) {
        updatedEmission.complete(items);
      }
    });
    addTearDown(subscription.cancel);

    final initial = await initialEmission.future.timeout(
      const Duration(seconds: 2),
    );
    expect(initial.single.batches, hasLength(1));

    final backup = jsonDecode(await repository.exportJson()) as Map<String, dynamic>;
    final batches = (backup['batches'] as List).cast<Map<String, dynamic>>();
    batches.add({
      ...batches.single,
      'id': 'batch-imported',
      'batch_no': 'B-IMPORT',
      'created_at': '2026-09-18T08:00:00.000',
      'updated_at': '2026-09-18T08:00:00.000',
    });

    final report = await repository.importJson(jsonEncode(backup));
    expect(report.imported, 1);

    final updated = await updatedEmission.future.timeout(
      const Duration(seconds: 2),
    );
    expect(updated.single.batches, hasLength(2));
    expect(updated.single.batches.map((batch) => batch.id), contains('batch-imported'));
  });

  test('已耗尽批次报废后仍可完成导出导入往返', () async {
    final inventory = InventoryRepository(database);
    final productId = await inventory.createProductWithBatch(
      const IntakeDraft(
        name: '往返测试物品',
        category: '其他物品',
        quantity: 1,
      ),
    );
    final batch = (await database.select(database.productBatches).get()).single;
    await inventory.consumeBatch(productId, batch.id, 1);
    await inventory.discardBatch(batch.id);

    final content = await repository.exportJson();
    final importedDatabase = AppDatabase.forTesting(NativeDatabase.memory());
    extraDatabases.add(importedDatabase);
    final imported = await BackupRepository(importedDatabase).importJson(content);

    expect(imported.imported, 4);
    expect(await importedDatabase.select(importedDatabase.products).get(), hasLength(1));
    expect(await importedDatabase.select(importedDatabase.productBatches).get(), hasLength(1));
    expect(await importedDatabase.select(importedDatabase.stockMovements).get(), hasLength(2));
  });

  test('AI 配置备份和导入不会保留 API Key', () async {
    await database.into(database.appSettings).insert(
          AppSettingsCompanion.insert(
            key: 'ai_api_profiles',
            value: jsonEncode([
              {'id': 'profile-1', 'name': '测试', 'apiKey': 'secret-value'},
            ]),
            updatedAt: DateTime(2026, 9, 11),
          ),
        );

    final exported = jsonDecode(await repository.exportJson()) as Map<String, dynamic>;
    final settings = (exported['settings'] as List).cast<Map<String, dynamic>>();
    expect(settings.where((row) => row['key'] == 'ai_api_profiles'), isEmpty);

    final target = AppDatabase.forTesting(NativeDatabase.memory());
    extraDatabases.add(target);
    await BackupRepository(target).importJson(jsonEncode({
      'format': 'momobox-backup',
      'version': 3,
      'products': [],
      'batches': [],
      'stock_movements': [],
      'shopping_entries': [],
      'settings': [
        {
          'key': 'ai_api_profiles',
          'value': jsonEncode([
            {'id': 'profile-1', 'apiKey': 'must-not-import'},
          ]),
          'updated_at': '2026-09-11T00:00:00.000',
        },
      ],
      'reminder_acknowledgements': [],
      'barcode_lookup_cache': [],
    }));
    expect(await target.select(target.appSettings).get(), isEmpty);
  });

  test('备份会导出并恢复提醒已处理记录', () async {
    final reminderRepository = ReminderRepository(database);
    await reminderRepository.acknowledge(
      reminderKey: 'product-1:low-stock',
      fingerprint: 'threshold:1',
    );
    final backup = await repository.exportJson();
    expect(backup, contains('reminder_acknowledgements'));

    final restoreDatabase = AppDatabase.forTesting(NativeDatabase.memory());
    extraDatabases.add(restoreDatabase);
    final restoreRepository = BackupRepository(restoreDatabase);
    await restoreRepository.importJson(backup);
    final records =
        await restoreDatabase.select(restoreDatabase.reminderAcknowledgments).get();
    expect(records, hasLength(1));
    expect(records.single.reminderKey, 'product-1:low-stock');
  });
}
