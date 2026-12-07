import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:momo_box/application/nas_auth_service.dart';
import 'package:momo_box/application/nas_connection_service.dart';
import 'package:momo_box/application/settings_service.dart';
import 'package:momo_box/data/nas/nas_api_client.dart';
import 'package:momo_box/data/repositories/nas_smart_home_repository.dart';
import 'package:momo_box/domain/models/inventory_models.dart';
import 'package:momo_box/domain/models/nas_family_device_models.dart';
import 'package:momo_box/domain/models/nas_homeassistant_models.dart';
import 'package:momo_box/domain/models/nas_models.dart';
import 'package:momo_box/presentation/controllers/nas_account_controller.dart';
import 'package:momo_box/presentation/controllers/providers.dart';
import 'package:momo_box/presentation/controllers/smart_home_controller.dart';
import 'package:momo_box/presentation/screens/ha_linkage_settings_screen.dart';
import 'package:momo_box/services/nas_credentials_service.dart';

import '../support/memory_settings_repository.dart';

void main() {
  testWidgets('管理员在 App 配置耗材组、配方、规则，然后停用规则', (tester) async {
    await tester.binding.setSurfaceSize(const Size(430, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final fixture = _Fixture();
    addTearDown(fixture.close);
    await tester.pumpWidget(fixture.app('admin'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('新建').at(0));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).first, '洗衣凝珠');
    await _choose(tester, 0, '测试凝珠');
    await _choose(tester, 0, '颗', unit: true);
    await tester.enterText(find.byType(TextFormField).last, '2');
    await _save(tester);
    expect(fixture.groups.single['items'], [
      {'product_id': 'product', 'quantity': 2, 'unit': 'capsule'},
    ]);

    await tester.tap(find.text('新建').at(1));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).first, '日常洗');
    await _choose(tester, 0, '洗衣凝珠');
    await _save(tester);
    expect(fixture.recipes.single['groups'], [
      {'group_id': 'group', 'quantity': 1, 'unit': 'cycle'},
    ]);

    await tester.tap(find.text('新建').at(2));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).first, '洗衣机完成');
    await _choose(tester, 0, '洗衣机 · sensor.washer');
    await _choose(tester, 1, '日常洗');
    await _save(tester);
    expect(fixture.rules.single, containsPair('requires_confirmation', true));
    expect(fixture.rules.single, containsPair('entity_id', 'sensor.washer'));
    expect(fixture.rules.single, containsPair('recipe_id', 'recipe'));
    expect(fixture.rules.single, containsPair('start_state', 'running'));
    expect(fixture.rules.single, containsPair('complete_state', 'completed'));

    await tester.tap(find.text('洗衣机完成'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    await _save(tester);
    expect(fixture.rules.single, containsPair('enabled', false));
    expect(fixture.requestedMethods, ['POST', 'POST', 'POST', 'PUT']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('普通成员不能进入耗材配置', (tester) async {
    final fixture = _Fixture();
    addTearDown(fixture.close);
    await tester.pumpWidget(fixture.app('member'));
    await tester.pumpAndSettle();
    expect(find.text('仅家庭创建者和管理员可配置耗材联动。'), findsOneWidget);
    expect(find.text('新建'), findsNothing);
    expect(fixture.reads, 0);
  });

  testWidgets('管理员读取米家程序值并保存对应配方', (tester) async {
    await tester.binding.setSurfaceSize(const Size(430, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final fixture = _Fixture();
    addTearDown(fixture.close);
    fixture.recipes.addAll([
      {'id': 'recipe', 'name': '日常洗', 'groups': []},
      {'id': 'quick-recipe', 'name': '快洗配方', 'groups': []},
    ]);
    await tester.pumpWidget(fixture.app('admin'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建').at(2));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).first, '米家洗衣机');
    await _choose(tester, 0, '洗衣机 · sensor.washer');
    await _choose(tester, 1, '日常洗');
    await tester.enterText(find.widgetWithText(TextFormField, '运行状态值'), '工作中');
    await tester.enterText(find.widgetWithText(TextFormField, '完成状态值'), '洗涤完成');
    await _choose(tester, 2, '洗衣程序 · select.washer_mode');
    await tester.ensureVisible(find.text('读取 HA 当前程序'));
    await tester.tap(find.text('读取 HA 当前程序'));
    await tester.pumpAndSettle();
    expect(find.text('当前值：快速洗'), findsOneWidget);
    expect(find.text('可选值：快速洗、混合洗'), findsOneWidget);
    await tester.ensureVisible(find.widgetWithText(TextFormField, '程序值'));
    await tester.enterText(find.widgetWithText(TextFormField, '程序值'), '快速洗');
    await _choose(tester, 3, '快洗配方');
    await _save(tester);
    expect(fixture.rules.single['program_entity_id'], 'select.washer_mode');
    expect(fixture.rules.single['program_recipes'], {'快速洗': 'quick-recipe'});
    expect(fixture.rules.single['start_state'], '工作中');
    expect(fixture.rules.single['complete_state'], '洗涤完成');
    expect(find.textContaining('1 个程序配方'), findsOneWidget);
  });
}

Future<void> _choose(
  WidgetTester tester,
  int index,
  String label, {
  bool unit = false,
}) async {
  final dropdowns =
      unit
          ? find.byType(DropdownButtonFormField<NasHaConsumableUnit>)
          : find.byType(DropdownButtonFormField<String>);
  await tester.ensureVisible(dropdowns.at(index));
  await tester.tap(dropdowns.at(index));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

Future<void> _save(WidgetTester tester) async {
  await tester.tap(find.widgetWithText(FilledButton, '保存'));
  await tester.pumpAndSettle();
  expect(
    find.byType(AlertDialog),
    findsNothing,
    reason: tester
        .widgetList<Text>(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(Text),
          ),
        )
        .map((text) => text.data)
        .whereType<String>()
        .join(' | '),
  );
}

class _Fixture {
  final settings = MemorySettingsRepository();
  final groups = <Map<String, dynamic>>[];
  final recipes = <Map<String, dynamic>>[];
  final rules = <Map<String, dynamic>>[];
  final requestedMethods = <String>[];
  int reads = 0;
  late final client = NasApiClient(
    'https://nas.example',
    client: MockClient((request) async {
      final path = request.url.path;
      if (request.method == 'GET') reads++;
      if (path.endsWith('/integrations')) {
        return _json({
          'integrations': [
            {
              'id': 'ha',
              'name': 'HA',
              'base_url': 'http://ha.local',
              'status': 'healthy',
              'created_at': '2026-12-07T00:00:00Z',
            },
          ],
        });
      }
      if (path.endsWith('/catalog')) {
        return _json({
          'entities': [
            {
              'id': 'entity',
              'integration_id': 'ha',
              'entity_id': 'sensor.washer',
              'domain': 'sensor',
              'name': '洗衣机',
              'is_visible': false,
              'is_controllable': false,
            },
            {
              'id': 'washer-mode',
              'integration_id': 'ha',
              'entity_id': 'select.washer_mode',
              'domain': 'select',
              'name': '洗衣程序',
              'is_visible': true,
              'is_controllable': false,
            },
          ],
        });
      }
      if (path.endsWith('/select.washer_mode/state')) {
        return _json({
          'entity_id': 'select.washer_mode',
          'state': '快速洗',
          'attributes': {
            'options': ['快速洗', '混合洗'],
          },
          'fetched_at': '2026-12-07T00:00:00Z',
        });
      }
      for (final (singular, plural, values) in [
        ('group', 'groups', groups),
        ('recipe', 'recipes', recipes),
        ('rule', 'rules', rules),
      ]) {
        if (!path.contains('-$plural')) continue;
        if (request.method == 'GET') return _json({plural: values});
        requestedMethods.add(request.method);
        final saved = jsonDecode(request.body) as Map<String, dynamic>;
        saved['id'] = singular;
        if (saved['description'] == '') saved.remove('description');
        values
          ..clear()
          ..add(saved);
        return _json({singular: saved});
      }
      throw StateError('Unexpected request: ${request.method} $path');
    }),
  )..setAccessToken('test-token');
  late final repository = NasSmartHomeRepository.withSession(
    client,
    isSessionCurrent: () => true,
  );

  Widget app(String role) => ProviderScope(
    overrides: [
      nasAccountProvider.overrideWith(
        (_) => _Account(SettingsService(settings), role),
      ),
      nasSmartHomeRepositoryProvider.overrideWithValue(repository),
      nasAppAccessProvider.overrideWithValue(NasAppAccess.connected),
      inventoryProvider.overrideWith(
        (_) => Stream.value(const [
          InventoryItem(
            id: 'product',
            name: '测试凝珠',
            category: '',
            brand: null,
            specification: null,
            barcode: null,
            location: null,
            unit: '颗',
            lowStockThreshold: 0,
            batches: [],
          ),
        ]),
      ),
      smartHomeControllerProvider.overrideWith(
        (_) =>
            SmartHomeController(NasSmartHomeRepository(null), nasAddress: ''),
      ),
    ],
    child: const MaterialApp(home: HaLinkageSettingsScreen()),
  );

  Future<void> close() async {
    repository.close();
    client.close();
    await settings.close();
  }
}

class _Account extends NasAccountController {
  _Account(SettingsService settings, String role)
    : super(
        settings: settings,
        connection: NasConnectionService(settings),
        credentials: NasCredentialsService(),
      ) {
    state = NasAccountState(
      status: NasAccountStatus.authenticated,
      auth: const NasAuthSnapshot(
        status: NasAuthStatus.authenticated,
        user: NasUser(id: 'user', email: 'user@example.test', nickname: 'user'),
      ),
      family: NasFamilyState(
        status: NasFamilyStatus.available,
        current: NasFamilyResponseDto(
          family: NasFamilyDto(
            id: 'family',
            name: '家庭',
            createdAt: DateTime.utc(2026),
          ),
          membership: NasFamilyMembershipDto(familyId: 'family', role: role),
        ),
      ),
    );
  }
}

http.Response _json(Object value) => http.Response(
  jsonEncode(value),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);
