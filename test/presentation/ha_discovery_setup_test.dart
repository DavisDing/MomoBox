import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:momo_box/presentation/controllers/providers.dart';
import 'package:momo_box/presentation/screens/smart_home_screen.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:momo_box/data/nas/nas_api_client.dart';
import 'package:momo_box/data/repositories/nas_smart_home_repository.dart';
import 'package:momo_box/domain/models/nas_homeassistant_models.dart';
import 'package:momo_box/presentation/controllers/smart_home_controller.dart';

http.Response _json(Object body, [int status = 200]) => http.Response(jsonEncode(body), status,
  headers: {'content-type': 'application/json; charset=utf-8'});

class _Fixture {
  bool saved = false;
  Map<String, dynamic>? fusion;
  bool fusionUnavailable = false;
  void Function()? afterLayout;
  void floor(int version, {bool revoked = false, bool hidden = false}) {
    saved = true;
    if (permissions.isEmpty) {
      permissions.add({'integration_id':'ha','entity_id':'light.kitchen','role':'owner',
        'can_view':true,'can_control':false,'allowed_commands':[]});
    }
    final group = 'b' * 32;
    fusion = {
      'revision': 'fusion-${version.toRadixString(16).padLeft(64,'0')}',
      'layout': {'row': {'group':group,'area':'','name':'组合灯','published':true,'hidden':hidden}},
      if (!revoked) 'plan': {
        'revision': 'model-$version',
        'model': {
          'outline': [[0,0],[120,0],[120,100],[0,100]],
          'slabs': [[0,0,120,100,0]],
          'walls': [[0,0,90,40]],
          'items': [['b',2,3,0,20,15,5,'fefefe']],
          'view': [-.34,.66],
        },
        'pins': [if (!hidden) {'group':group,'point':[40+version,50,20]}],
      },
    };
  }
  bool discoveryFails = false;
  String? failure;
  int saves = 0;
  int discoveries = 0;
  String? probeError;
  final requests = <http.Request>[];
  final permissions = <Map<String, dynamic>>[];
  late final client = NasApiClient('https://nas.example', client: MockClient((request) async {
    requests.add(request);
    final path = request.url.path;
    if (path.endsWith('/connection-test')) {
      if (probeError == 'RATE_LIMITED') {
        return http.Response('', 429, headers: {'retry-after': '23'});
      }
      if (probeError == 'HA_UNAVAILABLE') {
        return _json({'error': {'code': probeError, 'message': 'private upstream detail'}}, 503);
      }
      return _json({
        'connected': probeError == null,
        'checked_at': '2026-12-29T01:00:00Z',
        if (probeError != null) 'error_code': probeError,
      });
    }
    if (discoveries > 0 && failure != null && path.endsWith('/$failure')) {
      return _json({'error': {'code': 'UNAVAILABLE', 'message': 'offline'}}, 503);
    }
    if (path.endsWith('/integrations')) {
      if (request.method == 'POST') { saved = true; saves++; return _json(integration); }
      return _json({'integrations': saved ? [integration] : []});
    }
    if (path.endsWith('/integrations/ha')) { saves++; return _json(integration); }
    if (path.endsWith('/test')) return _json({'connected': true, 'checked_at': DateTime.now().toUtc().toIso8601String()});
    if (path.endsWith('/fusion')) {
      if (fusionUnavailable) return _json({'error':{'code':'HA_UNAVAILABLE','message':'offline'}},503);
      if (fusion != null) return _json(fusion!);
    }
    if (path.endsWith('/layout')) {
      afterLayout?.call();
      return http.Response('', 204);
    }
    if (path.endsWith('/discover') && request.url.queryParameters['preview'] == 'true') {
      return _json({
        'integration_id': 'ha', 'devices': 1, 'entities': 1, 'revision': 'snapshot',
        'changes': [{'action': 'add', 'name': '厨房灯', 'entity_id': 'light.kitchen'}],
      });
    }
    if (path.endsWith('/discover')) {
      discoveries++;
      if (discoveryFails) return _json({'error': {'code': 'HA_INTEGRATION_UNAVAILABLE', 'message': 'HA unavailable'}}, 503);
      return _json({'integration_id': failure == 'wrong_id' ? 'other' : 'ha',
        'devices': 1, 'entities': 1, if (failure == 'preview') 'revision': 'snapshot'});
    }
    if (path.endsWith('/catalog')) {
      return _json({'entities': [if (discoveries == 0 || failure != 'empty_catalog') entity]});
    }
    if (path.endsWith('/entities')) {
      return _json({'entities': permissions.any((p) => p['role'] == 'owner' && p['can_view'] == true) ? [entity] : []});
    }
    if (path.endsWith('/permissions')) {
      if (request.method == 'POST') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final permission = (body['permissions'] as List).cast<Map<String, dynamic>>().single;
        permissions.removeWhere((p) => p['role'] == permission['role']);
        permissions.add(permission);
        return http.Response('', 204);
      }
      return _json({'permissions': permissions});
    }
    if (path.endsWith('/state')) return _json({'entity_id': 'light.kitchen', 'state': 'off', 'attributes': {}, 'fetched_at': DateTime.now().toUtc().toIso8601String()});
    for (final name in ['groups', 'recipes', 'rules', 'suggestions']) {
      if (path.endsWith('-$name')) return _json({name: []});
    }
    return _json({}, 404);
  }))..setAccessToken('nas-session');
  late final repository = NasSmartHomeRepository.withSession(client, isSessionCurrent: () => true);
  late final controller = SmartHomeController(repository, nasAddress: 'https://nas.example', role: 'owner');
  final integration = {'id': 'ha', 'name': 'HA', 'base_url': 'http://ha.local:8123',
    'status': 'healthy', 'created_at': '2026-11-12T00:00:00Z'};
  final entity = {'id': 'row', 'integration_id': 'ha', 'entity_id': 'light.kitchen',
    'domain': 'light', 'name': '厨房灯', 'is_visible': true, 'is_controllable': true,
    'capabilities': ['on_off', 'brightness']};
  void close() { controller.dispose(); repository.close(); client.close(); }
}

void main() {
  test('共享布局缺少来源时仅保留管理目录，恢复后重新核对', () async {
    final f = _Fixture()..floor(1);
    addTearDown(f.close);
    f.fusion!['layout'].clear();
    f.entity['layout'] = {'group': 'old', 'name': '旧分组'};
    final c = f.controller;
    await c.refresh();
    expect(c.state.entityCatalog.single.id, 'row');
    expect(c.state.entityCatalog.single.groupId, isNull);
    expect(c.state.entityCatalog.single.isDailyVisible, isFalse);
    expect(c.state.devices, isEmpty);
    expect(f.requests.where((r) => r.url.path.endsWith('/state')), isEmpty);
    f.fusionUnavailable = true;
    await c.refresh();
    expect(c.state.devices, isEmpty);
    f.fusionUnavailable = false;
    f.floor(2);
    await c.refresh();
    expect(c.state.devices.single.name, '组合灯');
    f.entity['id'] = 'replacement';
    f.fusionUnavailable = true;
    await c.refresh();
    expect(c.state.devices, isEmpty);
  });

  test('同卡多路灯按各点位的授权实体回读，离线或撤权不发光', () async {
    final f = _Fixture()..floor(1);
    addTearDown(f.close);
    final group = 'b' * 32;
    f.fusion!['plan']['pins'] = [
      {'group': group, 'point': [1, 2], 'lamp_id': 'row'},
      {'group': group, 'point': [8, 9], 'lamp_id': 'extra'},
    ];
    final c = f.controller;
    await c.refresh();
    final home = c.state;
    final light = home.devices.single;
    final on = light.functions.single.copyWith(isOn: true);
    final other = on.copyWith(id: 'ha::light.other', isOn: false);
    final second = NasHaEntity.fromJson({...f.entity, 'id': 'extra', 'entity_id': 'light.other'})
        .withFusion({'group': group, 'name': '组合灯'}, home.fusion!.revision);
    final both = home.copyWith(entities: [...home.entities, second], devices: [
      light.copyWith(isOn: false, features: [on, other]),
    ]);
    expect(both.litFloorPins.single.lampId, 'row');
    expect(both.copyWith(entities: [second]).litFloorPins, isEmpty);
    expect(both.copyWith(devices: [
      light.copyWith(isOn: true, features: [on.copyWith(isReachable: false), other]),
    ]).litFloorPins, isEmpty);
  });

  test('Fusion 变更同步到同一张卡，失效版本不能发布，权限撤销清图', () async {
    final f = _Fixture()..floor(1);
    addTearDown(f.close);
    final c = f.controller;
    await c.refresh();
    final previous = c.state.entityCatalog.single;
    expect(previous.published, isTrue);
    expect(c.state.devices.single.name, '组合灯');
    expect(c.state.fusion!.plan!.pins.single.key,c.state.devices.single.cardKey);
    f.floor(2);
    await c.refresh();
    expect(c.state.fusion!.plan!.pins.single.point.x,42);
    await expectLater(c.changeLayout('publish',[previous],'灯'), throwsStateError);
    expect(f.requests.where((r)=>r.method=='PUT'),isEmpty);
    f.floor(3,hidden:true);
    await c.refresh();
    expect(c.state.devices,isEmpty);
    f.fusionUnavailable = true;
    await c.refresh();
    expect(c.state.fusion,isNull);
    expect(c.state.devices,isEmpty);
    expect(c.state.catalogError,isNotNull);
    await c.refresh();
    expect(c.state.devices,isEmpty);
    f.fusionUnavailable = false;
    f.floor(4,revoked:true);
    await c.refresh();
    expect(c.state.fusion!.plan,isNull);
    expect(c.state.devices.single.name,'组合灯');
  });

  test('Fusion 单件发布不跨卡，保存回读必须匹配选择的原卡和发布状态', () async {
    final f = _Fixture()..floor(1);
    addTearDown(f.close);
    final layout = f.fusion!['layout'] as Map;
    layout['row']['published'] = false;
    layout['extra'] = <String, Object>{
      'group': 'c' * 32, 'name': '桌灯', 'area': '', 'published': false, 'hidden': false,
    };
    final c = f.controller;
    await c.refresh();
    final shared = c.state.fusion!;
    final items = shared.apply([
      c.state.entityCatalog.single,
      NasHaEntity.fromJson({...f.entity, 'id': 'extra', 'entity_id': 'light.desk'}),
    ]);
    expect(shared.canPublish(items, batch: false), isFalse);
    expect(shared.canPublish(items, batch: true), isTrue);
    final selection = c.state.entityCatalog;
    await expectLater(c.changeLayout('publish', selection, '厨房'), throwsStateError);
    expect(f.requests.where((r) => r.method == 'PUT'), isEmpty);
    f.afterLayout = () {
      f.floor(2);
      f.fusion!['layout']['row']['published'] = false;
    };
    await expectLater(c.changeLayout('publish', selection, '厨房', approved: true, exclusive: true),
        throwsStateError);
    f.afterLayout = () => f.floor(3);
    await c.changeLayout('publish_batch', c.state.entityCatalog, '', approved: true, exclusive: true);
    expect(c.state.entityCatalog.single.published, isTrue);
    expect(c.state.fusion!.publicationMatches(selection, published: true, name: '其他名称'), isFalse);
    expect(f.requests.where((r) => r.method == 'PUT'), hasLength(2));
  });

  testWidgets('户型页面支持横竖屏、选中、视角和撤权，查看不发命令', (tester) async {
    final f = _Fixture()..floor(1);
    addTearDown(f.client.close);
    addTearDown(f.repository.close);
    final c = f.controller;
    await c.refresh();
    await tester.binding.setSurfaceSize(const Size(390,844));
    addTearDown(()=>tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ProviderScope(overrides:[
      smartHomeControllerProvider.overrideWith((_)=>c),
    ],child:const MaterialApp(home:HomeFloorPlanScreen())));
    await tester.pumpAndSettle();
    expect(find.text('组合灯'),findsOneWidget);
    for(final name in ['放大','缩小','切换旋转','复位']){
      await tester.tap(find.byTooltip(name));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('组合灯'));
    await tester.pumpAndSettle();
    expect(find.text('组合灯'),findsAtLeastNWidgets(2));
    await tester.binding.setSurfaceSize(const Size(844,390));
    await tester.pumpAndSettle();
    expect(tester.takeException(),isNull);
    f.floor(2,revoked:true);
    await tester.tap(find.byTooltip('刷新户型'));
    await tester.pumpAndSettle();
    expect(find.text('当前没有可查看的户型图'),findsOneWidget);
    expect(find.text('组合灯'),findsNothing);
    expect(f.requests.where((r)=>r.url.path.contains('/commands')),isEmpty);
  });

  test('Fusion 解析异常只移除户型，发布确认不会自动补齐', () async {
    final f = _Fixture()..floor(1);
    addTearDown(f.close);
    f.fusion!['plan']['model']['items']=[['url','bad']];
    await f.controller.refresh();
    expect(f.controller.state.fusion!.plan,isNull);
    final rows = f.controller.state.entityCatalog;
    await f.repository.changeLayout('ha','publish',rows,'灯');
    final payload = jsonDecode(f.requests.last.body);
    expect(payload['approved'],false);
    expect(payload['exclusive'],false);
    expect(payload['members'].single['revision'],f.fusion!['revision']);
    await f.repository.changeLayout('ha', 'publish_batch', rows, '', approved: true, exclusive: true);
    final batch = jsonDecode(f.requests.last.body);
    expect(batch['action'], 'publish_batch');
    expect(batch['approved'], isTrue);
    expect(batch['exclusive'], isTrue);
    expect(batch['name'], isEmpty);
    expect(batch['members'].single['revision'], f.fusion!['revision']);
  });

  test('连接测试保留 NAS 指定的等待时间', () async {
    final fixture = _Fixture()..probeError = 'RATE_LIMITED';
    addTearDown(fixture.close);
    final result = await fixture.controller.probeConnection(
      baseUrl: Uri.parse('http://new.local:8123/'),
      accessToken: 'temporary-ha-token',
    );
    expect(result.connected, isFalse);
    expect(result.message, contains('23 秒'));
  });

  test('首次配置可先测试，不创建集成、不发现设备、不更新在线状态', () async {
    final fixture = _Fixture();
    addTearDown(fixture.close);
    final controller = fixture.controller;
    await controller.refresh();
    final before = controller.state;
    fixture.requests.clear();
    final result = await controller.probeConnection(
      baseUrl: Uri.parse('http://new.local:8123/'),
      accessToken: ' temporary-ha-token ',
    );
    expect(result.connected, isTrue);
    expect(result.message, contains('尚未保存'));
    final request = fixture.requests.single;
    expect(request.method, 'POST');
    expect(request.url.path, '/api/v1/home-assistant/connection-test');
    expect(request.url.hasQuery, isFalse);
    expect(jsonDecode(request.body), {
      'base_url': 'http://new.local:8123', 'access_token': 'temporary-ha-token',
    });
    expect(controller.state, same(before));
    expect(fixture.saves, 0);
    expect(fixture.discoveries, 0);
  });

  test('仅原地址留空时可用已存令牌，输入新令牌后不回退，失败不改变原连接', () async {
    final fixture = _Fixture()..saved = true;
    addTearDown(fixture.close);
    final controller = fixture.controller;
    await controller.refresh();
    final before = controller.state;
    final original = before.activeIntegration!.baseUrl;
    final other = Uri.parse('https://new.local');
    fixture.requests.clear();
    final missing = await controller.probeConnection(baseUrl: other, accessToken: '');
    expect(missing.connected, isFalse);
    expect(fixture.requests, isEmpty);
    final saved = await controller.probeConnection(baseUrl: original, accessToken: '');
    expect(saved.connected, isTrue);
    expect(jsonDecode(fixture.requests.single.body), {
      'base_url': 'http://ha.local:8123', 'integration_id': 'ha',
    });
    fixture.probeError = 'invalid_credentials';
    final denied = await controller.probeConnection(baseUrl: original, accessToken: 'replacement-ha-token');
    expect(denied.connected, isFalse);
    expect(denied.message, contains('令牌'));
    expect(jsonDecode(fixture.requests.last.body), {
      'base_url': 'http://ha.local:8123', 'access_token': 'replacement-ha-token',
    });
    fixture.probeError = 'HA_UNAVAILABLE';
    final offline = await controller.probeConnection(baseUrl: other, accessToken: 'another-ha-token');
    expect(offline.connected, isFalse);
    expect(offline.message, contains('NAS 无法连接 HA'));
    expect(offline.message, isNot(contains('private upstream detail')));
    expect(fixture.requests, hasLength(3));
    expect(controller.state, same(before));
    expect(fixture.saves, 0);
    expect(fixture.discoveries, 0);
  });

  test('发现预览和布局更新不发送控制或授予权限，提交只用目录版本', () async {
    final fixture = _Fixture()..saved = true;
    addTearDown(fixture.close);
    final controller = fixture.controller;
    await controller.refresh();
    final plan = await controller.previewDiscovery();
    expect(plan.changes.single, contains('新增'));
    expect(fixture.discoveries, 0);
    expect(await controller.discoverEntities(plan: plan), isTrue);
    expect(fixture.discoveries, 1);
    expect(fixture.requests.lastWhere((r) => r.url.path.endsWith('/discover'))
        .url.queryParameters['revision'], 'snapshot');
    final item = controller.state.entityCatalog.single;
    await controller.changeLayout('group', [item], '厨房');
    final request = fixture.requests.singleWhere((r) => r.url.path.endsWith('/layout'));
    expect(request.method, 'PUT');
    expect(jsonDecode(request.body), {
      'action': 'group', 'name': '厨房', 'members': [{'id': 'row', 'revision': ''}],
    });
    expect(controller.state.devices, isEmpty);
    expect(fixture.permissions, isEmpty);
    await expectLater(controller.changeLayout('hide', [item], ''), throwsStateError);
  });

  for (final failure in ['catalog', 'empty_catalog', 'integrations', 'preview', 'wrong_id']) {
    test('提交后刷新或回执异常时不报告发现成功 $failure', () async {
      final fixture = _Fixture()..saved = true;
      addTearDown(fixture.close);
      final controller = fixture.controller;
      await controller.refresh();
      final plan = await controller.previewDiscovery();
      fixture.failure = failure;
      expect(await controller.discoverEntities(plan: plan), isFalse);
      expect(fixture.discoveries, 1);
      expect(controller.state.commandError, isNotNull);
      expect(controller.state.message ?? '', isNot(contains('目录已同步')));
      if (failure == 'catalog') expect(controller.state.catalogError, isNotNull);
    });
  }

  test('忙、空白版本和混用预览参数均不提交目录', () async {
    final fixture = _Fixture()..saved = true;
    addTearDown(fixture.close);
    final controller = fixture.controller;
    await controller.refresh();
    final plan = await controller.previewDiscovery();
    final refreshing = controller.refresh();
    expect(await controller.discoverEntities(plan: plan), isFalse);
    await refreshing;
    for (final revision in ['', '  ']) {
      expect(await controller.discoverEntities(plan: NasHaDiscoverResult(
        integrationId: 'ha', devices: 1, entities: 1, revision: revision,
      )), isFalse);
      await expectLater(fixture.repository.discover('ha', revision: revision), throwsArgumentError);
    }
    await expectLater(fixture.repository.discover('ha', preview: true, revision: 'snapshot'),
        throwsArgumentError);
    expect(fixture.discoveries, 0);
  });

  test('保存已有连接只刷新，不绕过发现预览', () async {
    final fixture = _Fixture()..saved = true;
    addTearDown(fixture.close);
    final controller = fixture.controller;
    await controller.refresh();
    await controller.configureIntegration(name: 'HA',
        baseUrl: Uri.parse('http://ha.local:8123'), accessToken: 'secret-ha-token-test');
    expect(fixture.saves, 1);
    expect(fixture.discoveries, 0);
    expect(controller.state.message, contains('预览'));
  });

  for (final discoveryFails in [false, true]) {
    test('save triggers discovery; failure=$discoveryFails preserves integration and supports retry', () async {
      final fixture = _Fixture()..discoveryFails = discoveryFails;
      addTearDown(fixture.close);
      final controller = fixture.controller;
      await controller.refresh();
      await controller.configureIntegration(name: 'HA', baseUrl: Uri.parse('http://ha.local:8123'), accessToken: 'secret-ha-token-test');
      expect(fixture.saves, 1, reason: 'configure must persist the new integration');
      expect(fixture.discoveries, 1);
      expect(controller.state.integrations.single.id, 'ha');
      if (discoveryFails) {
        expect(controller.state.commandError, contains('实体发现失败'));
        fixture.discoveryFails = false;
        await controller.discoverEntities();
        expect(fixture.saves, 1);
        expect(fixture.discoveries, 2);
      }
      expect(controller.state.entityCatalog.single.name, '厨房灯');
      expect(controller.state.entities, isEmpty);
      expect(controller.state.devices, isEmpty);
      expect(controller.state.entityStates, isEmpty);
      expect(fixture.permissions, isEmpty);
      expect(fixture.requests.where((r) => r.url.path.endsWith('/state')), isEmpty);
      expect(controller.state.commandError, isNull);
      expect(await controller.updateDevicePermissions(const [NasHaEntityPermission(integrationId: 'ha', entityId: 'light.kitchen', entityRowId: 'row', role: 'owner', canView: true, canControl: false, allowedCommands: [])]), isTrue);
      expect(controller.state.entities, hasLength(1));
      expect(controller.state.entityStates['ha::light.kitchen']!.state, 'off');
      expect(controller.powerUnavailableReason('ha::light.kitchen', turnOn: true), isNotNull);
    });
  }
}
