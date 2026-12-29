import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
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
    if (path.endsWith('/layout')) return http.Response('', 204);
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
      if (request.method == 'PUT') {
        final permission = jsonDecode(request.body) as Map<String, dynamic>;
        permissions.removeWhere((p) => p['role'] == permission['role']);
        permissions.add(permission);
        return _json(permission);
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
      expect(controller.state.message ?? '', isNot(contains('实体发现完成')));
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
      await controller.updatePermission(const NasHaEntityPermission(integrationId: 'ha', entityId: 'light.kitchen', role: 'owner', canView: true, canControl: false, allowedCommands: []));
      expect(controller.state.entities, hasLength(1));
      expect(controller.state.entityStates['ha::light.kitchen']!.state, 'off');
      expect(controller.powerUnavailableReason('ha::light.kitchen', turnOn: true), isNotNull);
    });
  }
}
