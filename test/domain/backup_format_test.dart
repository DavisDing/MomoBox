import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:momo_box/domain/backup/backup_format.dart';

Map<String, Object?> validDocument() => {
      'format': BackupFormat.formatName,
      'version': BackupFormat.supportedVersion,
      'products': [],
      'batches': [],
      'stock_movements': [],
      'shopping_entries': [],
      'settings': [],
      'reminder_acknowledgements': [],
      'barcode_lookup_cache': [],
    };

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

void main() {
  test('设置值允许空文本，但字段仍必需且必须为文本', () {
    final setting = <String, Object?>{
      'key': 'ai_secondary_endpoint',
      'value': '',
      'updated_at': '2026-09-15T00:00:00.000',
    };
    final document = validDocument()..['settings'] = [setting];
    final parsed = BackupFormat.parse(jsonEncode(document));
    expect(BackupFormat.records(parsed, 'settings').single['value'], '');

    final invalid = [
      {...setting}..remove('value'),
      {...setting, 'value': null},
      {...setting, 'value': 123},
      {...setting, 'key': ''},
    ];
    for (final row in invalid) {
      final input = validDocument()..['settings'] = [row];
      expect(
        () => BackupFormat.records(BackupFormat.parse(jsonEncode(input)), 'settings'),
        throwsFormatException,
      );
    }
  });

  test('接受完整的当前版本备份结构', () {
    final document = BackupFormat.parse(jsonEncode(validDocument()));
    expect(BackupFormat.records(document, 'products'), isEmpty);
  });

  test('流水数量符号必须与业务类型一致，允许零数量报废', () {
    Map<String,Object?> movement(String type,int quantity) => {
      'id':'movement-$type-$quantity','product_id':'product-1','batch_id':'batch-1',
      'type':type,'quantity':quantity,'note':'test','created_at':'2026-09-02T08:00:00.000',
    };
    final zeroDiscard=validDocument()..['stock_movements']=[movement('discard',0)];
    expect(BackupFormat.records(BackupFormat.parse(jsonEncode(zeroDiscard)),'stock_movements'),hasLength(1));
    for(final row in [movement('consume',0),movement('consume',2),movement('discard',1),movement('intake',-1),
      movement('restock', -2), movement('adjust', 0), movement('adjustment', 0),
      movement('unsupported', 1)]) {
      final bad=validDocument()..['stock_movements']=[row];
      expect(()=>BackupFormat.records(BackupFormat.parse(jsonEncode(bad)),'stock_movements'),throwsFormatException);
    }
  });

  test('拒绝无效 JSON、错误备份头、错误版本或缺少必需数据段', () {
    expect(() => BackupFormat.parse('{'), throwsA(isA<FormatException>()));
    expect(
      () => BackupFormat.parse(jsonEncode({...validDocument(), 'format': 'other'})),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => BackupFormat.parse(jsonEncode({...validDocument(), 'version': 1.0})),
      throwsA(isA<FormatException>()),
    );
    final missingProducts = validDocument()..remove('products');
    expect(
      () => BackupFormat.parse(jsonEncode(missingProducts)),
      throwsA(isA<FormatException>()),
    );
  });

  test('校验备份头中的导出时间，避免接受损坏的头部元数据', () {
    final valid = validDocument()..['exported_at'] = '2026-09-20T08:00:00.000Z';
    expect(BackupFormat.parse(jsonEncode(valid)), isNotEmpty);

    for (final value in [123, 'not-a-date', '2026-02-29T00:00:00Z']) {
      final invalid = validDocument()..['exported_at'] = value;
      expect(
        () => BackupFormat.parse(jsonEncode(invalid)),
        throwsA(isA<FormatException>()),
      );
    }
  });

  test('拒绝非对象、缺字段、错误字段类型或错误库存约束的备份记录', () {
    final nonObject = validDocument()..['products'] = ['not-a-record'];
    expect(
      () => BackupFormat.records(BackupFormat.parse(jsonEncode(nonObject)), 'products'),
      throwsA(isA<FormatException>()),
    );

    final missingField = validProduct()..remove('name');
    final wrongType = validProduct()..['low_stock_threshold'] = '1';
    final negativeStock = validProduct()..['low_stock_threshold'] = 0;
    final invalidDate = validProduct()..['created_at'] = '2028-02-30T00:15:00+08:00';
    for (final product in [missingField, wrongType, negativeStock, invalidDate]) {
      final document = validDocument()..['products'] = [product];
      expect(
        () => BackupFormat.records(BackupFormat.parse(jsonEncode(document)), 'products'),
        throwsA(isA<FormatException>()),
      );
    }
  });
  test('v1 备份缺少提醒确认段时按空列表兼容导入', () {
    final legacy = validDocument()
      ..['version'] = 1
      ..remove('reminder_acknowledgements');
    final document = BackupFormat.parse(jsonEncode(legacy));
    expect(BackupFormat.records(document, 'reminder_acknowledgements'), isEmpty);
  });

  test('校验提醒确认记录的必填字段和日期', () {
    final invalid = validDocument()
      ..['reminder_acknowledgements'] = [
        {
          'reminder_key': 'product-1:low-stock',
          'fingerprint': 'threshold:1',
          'acknowledged_at': 'not-a-date',
        },
      ];
    expect(
      () => BackupFormat.records(BackupFormat.parse(jsonEncode(invalid)), 'reminder_acknowledgements'),
      throwsA(isA<FormatException>()),
    );
  });
}
