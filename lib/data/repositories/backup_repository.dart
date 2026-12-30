import 'dart:convert';

import 'package:drift/drift.dart';

import '../../core/database/app_database.dart';
import '../../domain/backup/backup_format.dart';
import 'calendar_date_repository.dart';

class ImportFailure {
  const ImportFailure({
    required this.section,
    required this.index,
    required this.message,
  });

  final String section;
  final int index;
  final String message;

  @override
  String toString() => '$section 第 $index 条：$message';
}

class BackupImportException implements Exception {
  const BackupImportException(this.failures);

  final List<ImportFailure> failures;

  @override
  String toString() =>
      '备份导入失败：\n${failures.map((failure) => '• $failure').join('\n')}';
}

class ImportReport {
  const ImportReport({
    required this.imported,
    required this.skipped,
    this.failures = const [],
    this.excludedSettings = 0,
  });

  final int imported;

  /// Includes duplicate records and settings excluded by migration policy.
  final int skipped;
  final int excludedSettings;
  final List<ImportFailure> failures;

  bool get hasFailures => failures.isNotEmpty;
}

class BackupRepository {
  BackupRepository(this._database, {this.assertWritable});

  final AppDatabase _database;
  final void Function()? assertWritable;

  Future<String> exportJson() => _database.transaction(() async {
        final products = await _database.select(_database.products).get();
        final batches = await _database.select(_database.productBatches).get();
        final movements = await _database.select(_database.stockMovements).get();
        final shopping = await _database.select(_database.shoppingEntries).get();
        final settings = await _database.select(_database.appSettings).get();
        final acknowledgements =
            await _database.select(_database.reminderAcknowledgments).get();
        final barcodeCache =
            await _database.select(_database.barcodeLookupCache).get();
        final calendarBatches = await Future.wait(batches.map((batch) async {
          final calendar = await CalendarDateRepository(_database).read(batch.id);
          return {..._batchToJson(batch),
            if (calendar['produced_date'] != null) 'production_date': calendar['produced_date'],
            if (calendar['expiry_date'] != null) 'expiry_date': calendar['expiry_date']};
        }));

        return const JsonEncoder.withIndent('  ').convert({
          'format': BackupFormat.formatName,
          'version': BackupFormat.supportedVersion,
          'exported_at': DateTime.now().toUtc().toIso8601String(),
          'coverage': BackupFormat.coverage,
          'products': products.map(_productToJson).toList(),
          'batches': calendarBatches,
          'stock_movements': movements.map(_movementToJson).toList(),
          'shopping_entries': shopping.map(_shoppingToJson).toList(),
          'settings': settings
              .where((row) => BackupFormat.isPortableSetting(row.key))
              .map(_settingToJson)
              .toList(),
          'reminder_acknowledgements':
              acknowledgements.map(_acknowledgementToJson).toList(),
          'barcode_lookup_cache': barcodeCache.map(_barcodeCacheToJson).toList(),
        });
      });

  Future<ImportReport> importJson(String content) async {
    // Materialize and validate every section before opening the write
    // transaction. This keeps malformed records from ever becoming a partial
    // restore, even when a later section is invalid.
    final document = BackupFormat.parse(content);
    final products = _records(document, 'products');
    final batches = _records(document, 'batches');
    final movements = _records(document, 'stock_movements');
    final shopping = _records(document, 'shopping_entries');
    final rawSettings = _records(document, 'settings');
    final settings = _portableSettings(rawSettings);
    final excludedSettings = rawSettings.length - settings.length;
    final acknowledgements = _records(document, 'reminder_acknowledgements');
    final barcodeCache = _records(document, 'barcode_lookup_cache');
    var imported = 0;
    var skipped = excludedSettings;

    await _database.transaction(() async {
      assertWritable?.call();
      final failures = await _validateReferences(
        products: products,
        batches: batches,
        movements: movements,
        shopping: shopping,
        settings: settings,
        acknowledgements: acknowledgements,
        barcodeCache: barcodeCache,
      );
      if (failures.isNotEmpty) {
        throw BackupImportException(List.unmodifiable(failures));
      }

      for (final raw in products) {
        final row = raw;
        if (await _exists(_database.products, row['id'] as String)) {
          skipped++;
          continue;
        }
        await _database.into(_database.products).insert(_productFromJson(row));
        imported++;
      }
      for (final raw in batches) {
        final row = raw;
        if (await _exists(_database.productBatches, row['id'] as String)) {
          skipped++;
          continue;
        }
        await _database.into(_database.productBatches).insert(_batchFromJson(row));
        final calendar = <String, dynamic>{};
        for (final key in ['production_date', 'expiry_date']) {
          final value = row[key];
          if (value == null || (value is String && RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value))) {
            calendar[key] = value;
          }
        }
        await CalendarDateRepository(_database).applyPayload(row['id'] as String, calendar);
        imported++;
      }
      for (final raw in movements) {
        final row = raw;
        if (await _exists(_database.stockMovements, row['id'] as String)) {
          skipped++;
          continue;
        }
        await _database.into(_database.stockMovements).insert(_movementFromJson(row));
        imported++;
      }
      for (final raw in shopping) {
        final row = raw;
        if (await _exists(_database.shoppingEntries, row['id'] as String)) {
          skipped++;
          continue;
        }
        await _database.into(_database.shoppingEntries).insert(_shoppingFromJson(row));
        imported++;
      }
      for (final raw in settings) {
        final row = raw;
        if (await _exists(_database.appSettings, row['key'] as String, column: 'key')) {
          skipped++;
          continue;
        }
        await _database.into(_database.appSettings).insert(_settingFromJson(row));
        imported++;
      }
      for (final raw in acknowledgements) {
        final row = raw;
        if (await _exists(
          _database.reminderAcknowledgments,
          row['reminder_key'] as String,
          column: 'reminder_key',
        )) {
          skipped++;
          continue;
        }
        await _database.into(_database.reminderAcknowledgments).insert(_acknowledgementFromJson(row));
        imported++;
      }
      for (final raw in barcodeCache) {
        final row = raw;
        if (await _exists(_database.barcodeLookupCache, row['barcode'] as String, column: 'barcode')) {
          skipped++;
          continue;
        }
        await _database.into(_database.barcodeLookupCache).insert(_barcodeCacheFromJson(row));
        imported++;
      }
      assertWritable?.call();
    });
    return ImportReport(
      imported: imported,
      skipped: skipped,
      excludedSettings: excludedSettings,
    );
  }

  List<Map<String, dynamic>> _records(
    Map<String, dynamic> document,
    String section,
  ) {
    try {
      return BackupFormat.records(document, section);
    } on FormatException catch (error) {
      throw BackupImportException([
        ImportFailure(section: section, index: 0, message: error.message),
      ]);
    }
  }

  List<Map<String, dynamic>> _portableSettings(
    List<Map<String, dynamic>> records,
  ) {
    final portable = <Map<String, dynamic>>[];
    for (var index = 0; index < records.length; index++) {
      final row = records[index];
      try {
        final value = BackupFormat.portableSettingValue(
          row['key'] as String,
          row['value'] as String,
        );
        if (value != null) portable.add({...row, 'value': value});
      } on FormatException catch (error) {
        throw BackupImportException([
          ImportFailure(
            section: 'settings',
            index: index + 1,
            message: error.message,
          ),
        ]);
      }
    }
    return portable;
  }

  Future<List<ImportFailure>> _validateReferences({
    required List<Map<String, dynamic>> products,
    required List<Map<String, dynamic>> batches,
    required List<Map<String, dynamic>> movements,
    required List<Map<String, dynamic>> shopping,
    required List<Map<String, dynamic>> settings,
    required List<Map<String, dynamic>> acknowledgements,
    required List<Map<String, dynamic>> barcodeCache,
  }) async {
    final existingProductRows = await _database.select(_database.products).get();
    final existingProducts = existingProductRows.map((row) => row.id).toSet();
    // Existing IDs win on restore, including their current deletion state.
    final deletedProductIds = {
      for (final row in existingProductRows)
        if (row.deletedAt != null) row.id,
      for (final row in products)
        if (!existingProducts.contains(row['id']) && row['deleted_at'] != null)
          row['id'] as String,
    };
    final existingBatches = await _database.select(_database.productBatches).get();
    final existingBatchProductById = {
      for (final row in existingBatches) row.id: row.productId,
    };
    final existingMovementIds =
        (await _database.select(_database.stockMovements).get()).map((row) => row.id).toSet();
    final existingShoppingIds =
        (await _database.select(_database.shoppingEntries).get()).map((row) => row.id).toSet();
    final failures = <ImportFailure>[];

    void checkUnique(String section, List<Map<String, dynamic>> rows, String field) {
      final seen = <String>{};
      for (var i = 0; i < rows.length; i++) {
        final value = rows[i][field] as String;
        if (!seen.add(value)) {
          failures.add(ImportFailure(
            section: section,
            index: i + 1,
            message: '备份内部存在重复的 $field：$value。',
          ));
        }
      }
    }

    checkUnique('products', products, 'id');
    checkUnique('batches', batches, 'id');
    checkUnique('stock_movements', movements, 'id');
    checkUnique('shopping_entries', shopping, 'id');
    checkUnique('settings', settings, 'key');
    checkUnique('reminder_acknowledgements', acknowledgements, 'reminder_key');
    checkUnique('barcode_lookup_cache', barcodeCache, 'barcode');

    final incomingProducts = products.map((row) => row['id'] as String).toSet();
    final allProductIds = {...existingProducts, ...incomingProducts};
    final incomingBatchById = {
      for (final row in batches) row['id'] as String: row,
    };
    final allBatchIds = {...existingBatchProductById.keys, ...incomingBatchById.keys};

    for (var i = 0; i < batches.length; i++) {
      final row = batches[i];
      if (existingBatchProductById.containsKey(row['id'])) continue;
      final productId = row['product_id'] as String;
      if (!allProductIds.contains(productId)) {
        failures.add(ImportFailure(
          section: 'batches',
          index: i + 1,
          message: '引用的商品不存在：$productId。',
        ));
      } else if (row['deleted_at'] == null &&
          row['is_discarded'] != true &&
          (row['remaining_quantity'] as int) > 0 &&
          deletedProductIds.contains(productId)) {
        final reason = existingProducts.contains(productId) ? '已在本机删除' : '在备份中已删除';
        failures.add(ImportFailure(
          section: 'batches',
          index: i + 1,
          message: '商品 $productId $reason，无法导入其有余量批次。请先核对备份与本机数据。',
        ));
      }
    }

    for (var i = 0; i < movements.length; i++) {
      final row = movements[i];
      if (existingMovementIds.contains(row['id'])) continue;
      final productId = row['product_id'] as String;
      if (!allProductIds.contains(productId)) {
        failures.add(ImportFailure(
          section: 'stock_movements',
          index: i + 1,
          message: '引用的商品不存在：$productId。',
        ));
      }
      final batchId = row['batch_id'] as String?;
      if (batchId != null) {
        if (!allBatchIds.contains(batchId)) {
          failures.add(ImportFailure(
            section: 'stock_movements',
            index: i + 1,
            message: '引用的批次不存在：$batchId。',
          ));
        } else {
          final batchProductId =
              existingBatchProductById[batchId] ??
              (incomingBatchById[batchId]?['product_id'] as String?);
          if (batchProductId != null && batchProductId != productId) {
            failures.add(ImportFailure(
              section: 'stock_movements',
              index: i + 1,
              message: '流水引用的批次不属于商品：$productId。',
            ));
          }
        }
      }
    }

    for (var i = 0; i < shopping.length; i++) {
      if (existingShoppingIds.contains(shopping[i]['id'])) continue;
      final productId = shopping[i]['product_id'] as String?;
      if (productId != null && !allProductIds.contains(productId)) {
        failures.add(ImportFailure(
          section: 'shopping_entries',
          index: i + 1,
          message: '引用的商品不存在：$productId。',
        ));
      }
    }
    return failures;
  }

  Future<bool> _exists<T extends Table>(
    TableInfo<T, dynamic> table,
    String value, {
    String column = 'id',
  }) async {
    // 所有 P0 表均以稳定 UUID/setting key 为主键；导入默认不覆盖已有记录。
    final result = await _database.customSelect(
      'SELECT 1 FROM ${table.actualTableName} WHERE $column = ? LIMIT 1',
      variables: [Variable<String>(value)],
    ).get();
    return result.isNotEmpty;
  }

  Map<String, Object?> _productToJson(ProductRecord row) => {
        'id': row.id,
        'name': row.name,
        'category': row.category,
        'brand': row.brand,
        'specification': row.specification,
        'barcode': row.barcode,
        'location': row.location,
        'unit': row.unit,
        'low_stock_threshold': row.lowStockThreshold,
        'created_at': row.createdAt.toUtc().toIso8601String(),
        'updated_at': row.updatedAt.toUtc().toIso8601String(),
        if (row.deletedAt != null) 'deleted_at': row.deletedAt!.toUtc().toIso8601String(),
      };

  Map<String, Object?> _batchToJson(BatchRecord row) => {
        'id': row.id,
        'product_id': row.productId,
        'batch_no': row.batchNo,
        'production_date': row.productionDate?.toIso8601String(),
        'expiry_date': row.expiryDate?.toIso8601String(),
        'date_source': row.dateSource,
        'date_precision': row.datePrecision,
        'initial_quantity': row.initialQuantity,
        'remaining_quantity': row.remainingQuantity,
        'is_opened': row.isOpened,
        'is_discarded': row.isDiscarded,
        'created_at': row.createdAt.toUtc().toIso8601String(),
        'updated_at': row.updatedAt.toUtc().toIso8601String(),
        if (row.deletedAt != null) 'deleted_at': row.deletedAt!.toUtc().toIso8601String(),
      };

  Map<String, Object?> _movementToJson(StockMovementRecord row) => {
        'id': row.id,
        'product_id': row.productId,
        'batch_id': row.batchId,
        'type': row.type,
        'quantity': row.quantity,
        'note': row.note,
        'created_at': row.createdAt.toUtc().toIso8601String(),
      };

  Map<String, Object?> _shoppingToJson(ShoppingEntryRecord row) => {
        'id': row.id,
        'product_id': row.productId,
        'item_name': row.itemName,
        'category': row.category,
        'target_quantity': row.targetQuantity,
        'reason': row.reason,
        'is_completed': row.isCompleted,
        'created_at': row.createdAt.toUtc().toIso8601String(),
        'updated_at': row.updatedAt.toUtc().toIso8601String(),
        if (row.deletedAt != null) 'deleted_at': row.deletedAt!.toUtc().toIso8601String(),
      };

  Map<String, Object?> _settingToJson(AppSettingRecord row) => {
        'key': row.key,
        'value': BackupFormat.portableSettingValue(row.key, row.value),
        'updated_at': row.updatedAt.toUtc().toIso8601String(),
      };

  Map<String, Object?> _acknowledgementToJson(ReminderAcknowledgmentRecord row) => {
        'reminder_key': row.reminderKey,
        'fingerprint': row.fingerprint,
        'acknowledged_at': row.acknowledgedAt.toUtc().toIso8601String(),
      };

  ProductsCompanion _productFromJson(Map<String, dynamic> row) => ProductsCompanion.insert(
        id: row['id'] as String,
        name: row['name'] as String,
        category: row['category'] as String,
        brand: Value(row['brand'] as String?),
        specification: Value(row['specification'] as String?),
        barcode: Value(row['barcode'] as String?),
        location: Value(row['location'] as String?),
        unit: Value(row['unit'] as String),
        lowStockThreshold: Value(row['low_stock_threshold'] as int),
        createdAt: DateTime.parse(row['created_at'] as String),
        updatedAt: DateTime.parse(row['updated_at'] as String),
        deletedAt: Value(_date(row['deleted_at'])),
      );

  ProductBatchesCompanion _batchFromJson(Map<String, dynamic> row) =>
      ProductBatchesCompanion.insert(
        id: row['id'] as String,
        productId: row['product_id'] as String,
        batchNo: Value(row['batch_no'] as String?),
        productionDate: Value(_date(row['production_date'])),
        expiryDate: Value(_date(row['expiry_date'])),
        dateSource: Value(row['date_source'] as String),
        datePrecision: Value(row['date_precision'] as String),
        initialQuantity: row['initial_quantity'] as int,
        remainingQuantity: row['remaining_quantity'] as int,
        isOpened: Value(row['is_opened'] as bool),
        isDiscarded: Value(row['is_discarded'] as bool),
        createdAt: DateTime.parse(row['created_at'] as String),
        updatedAt: DateTime.parse(row['updated_at'] as String),
        deletedAt: Value(_date(row['deleted_at'])),
      );

  StockMovementsCompanion _movementFromJson(Map<String, dynamic> row) =>
      StockMovementsCompanion.insert(
        id: row['id'] as String,
        productId: row['product_id'] as String,
        batchId: Value(row['batch_id'] as String?),
        type: row['type'] as String,
        quantity: row['quantity'] as int,
        note: Value(row['note'] as String?),
        createdAt: DateTime.parse(row['created_at'] as String),
      );

  ShoppingEntriesCompanion _shoppingFromJson(Map<String, dynamic> row) =>
      ShoppingEntriesCompanion.insert(
        id: row['id'] as String,
        productId: Value(row['product_id'] as String?),
        itemName: row['item_name'] as String,
        category: Value(row['category'] as String?),
        targetQuantity: Value(row['target_quantity'] as int),
        reason: Value(row['reason'] as String),
        isCompleted: Value(row['is_completed'] as bool),
        createdAt: DateTime.parse(row['created_at'] as String),
        updatedAt: DateTime.parse(row['updated_at'] as String),
        deletedAt: Value(_date(row['deleted_at'])),
      );

  AppSettingsCompanion _settingFromJson(Map<String, dynamic> row) {
    final key = row['key'] as String;
    final value = row['value'] as String;
    return AppSettingsCompanion.insert(
      key: key,
      // API keys are intentionally never imported into the ordinary SQLite
      // settings table. Users can add them again from the secure key screen.
      // Already filtered and sanitized before opening the transaction.
      value: value,
      updatedAt: DateTime.parse(row['updated_at'] as String),
    );
  }

  ReminderAcknowledgmentsCompanion _acknowledgementFromJson(
    Map<String, dynamic> row,
  ) =>
      ReminderAcknowledgmentsCompanion.insert(
        reminderKey: row['reminder_key'] as String,
        fingerprint: row['fingerprint'] as String,
        acknowledgedAt: DateTime.parse(row['acknowledged_at'] as String),
      );

  Map<String, Object?> _barcodeCacheToJson(BarcodeCacheRecord row) => {
        'barcode': row.barcode,
        'payload_json': row.payloadJson,
        'source': row.source,
        'fetched_at': row.fetchedAt.toUtc().toIso8601String(),
        'expires_at': row.expiresAt.toUtc().toIso8601String(),
      };

  BarcodeLookupCacheCompanion _barcodeCacheFromJson(Map<String, dynamic> row) => BarcodeLookupCacheCompanion.insert(
        barcode: row['barcode'] as String,
        payloadJson: Value(row['payload_json'] as String?),
        source: row['source'] as String,
        fetchedAt: DateTime.parse(row['fetched_at'] as String),
        expiresAt: DateTime.parse(row['expires_at'] as String),
      );

  DateTime? _date(Object? value) => value is String ? DateTime.parse(value) : null;
}
