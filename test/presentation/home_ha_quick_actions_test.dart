import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:momo_box/application/ai_inventory_action_service.dart';
import 'package:momo_box/application/inventory_service.dart';
import 'package:momo_box/application/nas_connection_service.dart';
import 'package:momo_box/application/settings_service.dart';
import 'package:momo_box/core/database/app_database.dart';
import 'package:momo_box/data/nas/nas_api_error.dart';
import 'package:momo_box/data/repositories/nas_smart_home_repository.dart';
import 'package:momo_box/data/repositories/inventory_repository.dart';
import 'package:momo_box/data/repositories/settings_repository.dart';
import 'package:momo_box/domain/models/inventory_models.dart';
import 'package:momo_box/domain/models/nas_homeassistant_models.dart';
import 'package:momo_box/domain/models/smart_home_models.dart';
import 'package:momo_box/presentation/controllers/providers.dart';
import 'package:momo_box/presentation/controllers/smart_home_controller.dart';
import 'package:momo_box/presentation/screens/home_screen.dart';
import 'package:momo_box/presentation/screens/smart_home_screen.dart';
import 'package:momo_box/presentation/widgets/momo_components.dart';

const _entityId = 'light.living_room';
const _deviceId = 'ha::$_entityId';

void main() {
  test('家庭样本的 29 个实体按归属显示 8 张日常卡，复位专用设备无空卡', () async {
    final groups = (jsonDecode(await File('tests/homekit_fusion/household.json')
        .readAsString()) as List).cast<Map<String, dynamic>>();
    final repository = _FakeHaRepository()
      ..entities = [
        for (final group in groups)
          for (final address in (group['entities'] as List).cast<String>())
            NasHaEntity.fromJson({
              'id': 'row-$address', 'integration_id': 'ha', 'entity_id': address,
              'name': address, 'device_id': group['name'], 'device_name': group['name'],
              'domain': address.split('.').first, 'is_visible': true, 'is_controllable': false,
              'management_only': address == 'button.factory_reset',
            }),
      ];
    repository.permissions = [
      for (final item in repository.entities)
        _permission(entityId: item.entityId, canControl: false, commands: []),
    ];
    final controller = await _controller(repository);
    addTearDown(controller.dispose);
    expect(repository.entities, hasLength(29));
    expect(controller.state.devices, hasLength(8));
    expect(controller.state.devices.singleWhere((d) => d.name == '路由器').features, hasLength(3));
    expect(controller.state.devices.singleWhere((d) => d.name == '摄像头').features, hasLength(7));
    expect(controller.state.devices.any((d) => d.name == '充电器'), isFalse);
  });

  test('设备归属仅使用实例内设备或显式组合，隐藏和未授权功能不进入摘要', () async {
    NasHaEntity channel(String name, {String? device, String? group, bool hidden = false,
        bool maintenance = false}) => NasHaEntity(
      id: 'row-$name', integrationId: 'ha', entityId: 'switch.$name', domain: 'switch',
      deviceId: device, deviceName: device == null ? null : '面板',
      groupId: group, groupName: group == null ? null : '手动组合',
      hidden: hidden, managementOnly: maintenance, name: name, isVisible: true,
      isControllable: true, capabilities: const ['turn_on', 'turn_off'],
    );
    final repository = _FakeHaRepository()
      ..entities = [
        channel('east', device: 'panel'), channel('west', device: 'panel'),
        channel('private', device: 'panel'), channel('hidden', device: 'panel', hidden: true),
        channel('reset', device: 'panel', maintenance: true),
        channel('detached', device: 'panel', group: 'override'),
        channel('standalone'), channel('unbound'),
      ];
    repository.permissions = [
      for (final entity in repository.entities)
        if (entity.name != 'private') _permission(entityId: entity.entityId),
    ];
    final controller = await _controller(repository);
    addTearDown(controller.dispose);
    final cards = controller.state.devices;
    expect(cards, hasLength(4));
    final panel = cards.singleWhere((item) => item.name == '面板');
    expect(panel.hasPower, isFalse);
    expect(panel.functions.map((e) => e.name), ['east', 'west']);
    expect(cards.singleWhere((item) => item.name == '手动组合').hasPower, isTrue);
    await controller.setDevicePower(panel.features.last.id, true);
    expect(repository.commandTargets, ['ha::switch.west']);
    expect(controller.state.devices.first.features.first.isOn, isFalse);
    expect(controller.state.devices.first.features.last.isOn, isTrue);
    final assistant = await controller.assistantContext();
    for (final excluded in ['private', 'hidden', 'reset']) {
      expect(assistant, isNot(contains('switch.$excluded')));
    }
  });

  test('温湿度同卡只读，单项不可用时保留另一项和单位', () async {
    final repository = _FakeHaRepository()
      ..entities = [
        for (final name in ['temperature', 'humidity'])
          NasHaEntity(id: name, integrationId: 'ha', entityId: 'sensor.$name',
            deviceId: 'env', deviceName: '温湿度计', name: name, domain: 'sensor',
            unit: name == 'temperature' ? '°C' : '%', isVisible: true, isControllable: false),
      ]
      ..readings = {
        'sensor.temperature': _state(entityId: 'sensor.temperature', value: '23.5'),
        'sensor.humidity': _state(entityId: 'sensor.humidity', value: 'unavailable'),
      };
    repository.permissions = [
      for (final entity in repository.entities) _permission(entityId: entity.entityId, canControl: false),
    ];
    final controller = await _controller(repository);
    addTearDown(controller.dispose);
    final card = controller.state.devices.single;
    expect(card.hasPower, isFalse);
    expect(card.statusText, contains('23.5 °C'));
    expect(card.statusText, contains('部分功能不可用'));
    expect(card.features.last.isReachable, isFalse);
  });

  test('风速保留 HA 档位原文，未授权或未发现的档位不发送', () async {
    const entityId = 'climate.room';
    const deviceId = 'ha::$entityId';
    final repository = _FakeHaRepository()
      ..entities = [
        _entity(
          entityId: entityId,
          domain: 'climate',
          capabilities: ['set_fan_mode'],
          fanModes: ['auto', 'Low Noise'],
        ),
      ]
      ..permissions = [_permission(entityId: entityId, commands: ['turn_on'])]
      ..remoteState = _state(
        entityId: entityId,
        value: 'cool',
        attributes: {'fan_mode': 'auto'},
      );
    final controller = await _controller(repository);
    addTearDown(controller.dispose);
    await controller.setClimateWindSpeed(deviceId, 'Low Noise');
    expect(repository.commands, isEmpty);

    repository.permissions = [
      _permission(entityId: entityId, commands: ['set_fan_mode']),
    ];
    await controller.refresh();
    await controller.setClimateWindSpeed(deviceId, 'low noise');
    expect(repository.commands, isEmpty);

    repository.result = _result(
      entityId: entityId,
      stateEntityId: entityId,
      command: 'set_fan_mode',
      value: 'cool',
      attributes: {'fan_mode': 'Low Noise'},
    );
    await controller.setClimateWindSpeed(deviceId, 'Low Noise');
    expect(repository.commandParameters.single, {'fan_mode': 'Low Noise'});
    expect(controller.state.devices.single.windSpeed, 'Low Noise');
    expect(await controller.assistantContext(), isNot(contains('set_fan_mode')));
  });

  test('空调保留六种运行模式和摆风，使用原始设定温度步长', () async {
    const source = 'climate.room';
    const id = 'ha::$source';
    const attrs = <String, dynamic>{
      'temperature': 24.0,
      'current_temperature': 27.0,
      'min_temp': 16.0,
      'max_temp': 30.0,
      'target_temp_step': 0.5,
      'swing_modes': ['off', 'vertical', 'horizontal'],
      'swing_mode': 'off',
    };
    final repository = _FakeHaRepository()
      ..entities = [_entity(
        entityId: source, domain: 'climate',
        capabilities: ['hvac_mode', 'temperature', 'set_swing_mode'],
        hvacModes: ['off', 'auto', 'heat', 'cool', 'dry', 'fan_only'],
      )]
      ..permissions = [_permission(entityId: source,
        commands: ['set_hvac_mode', 'set_temperature', 'set_swing_mode'])]
      ..remoteState = _state(entityId: source, value: 'cool', attributes: attrs);
    final controller = await _controller(repository);
    addTearDown(controller.dispose);
    expect(controller.state.devices.single.modes,
      ['关闭', '自动', '制热', '制冷', '除湿', '送风']);
    repository.result = _result(entityId: source, stateEntityId: source,
      value: 'cool', command: 'set_temperature',
      attributes: {...attrs, 'temperature': 24.5});
    await controller.updateClimateTemperature(id, 1);
    expect(repository.commandParameters.last, {'temperature': 24.5});
    repository.result = _result(entityId: source, stateEntityId: source,
      value: 'cool', command: 'set_swing_mode',
      attributes: {...attrs, 'temperature': 24.5, 'swing_mode': 'vertical'});
    await controller.setClimateSwingMode(id, 'vertical');
    expect(repository.commandParameters.last, {'swing_mode': 'vertical'});
    repository.result = _result(entityId: source, stateEntityId: source,
      value: 'dry', command: 'set_hvac_mode', attributes: attrs);
    await controller.setClimateMode(id, '除湿');
    expect(repository.commandParameters.last, {'hvac_mode': 'dry'});
    expect(controller.state.devices.single.mode, '除湿');
  });

  test('冷热区间调整成对发送并保留另一侧温度', () async {
    const source = 'climate.room';
    const id = 'ha::$source';
    const attrs = <String, dynamic>{
      'min_temp': 16.0, 'max_temp': 30.0, 'target_temp_step': 0.5,
      'target_temp_low': 21, 'target_temp_high': 27, 'supported_features': 2,
    };
    final repository = _FakeHaRepository()
      ..entities = [_entity(entityId: source, domain: 'climate',
          capabilities: ['temperature_range'], hvacModes: ['off', 'heat_cool'])]
      ..permissions = [_permission(entityId: source, commands: ['set_temperature'])]
      ..remoteState = _state(entityId: source, value: 'heat_cool', attributes: attrs);
    final controller = await _controller(repository);
    addTearDown(controller.dispose);
    repository.result = _result(entityId: source, stateEntityId: source,
        value: 'heat_cool', command: 'set_temperature',
        attributes: {...attrs, 'target_temp_high': 26.5});
    await controller.updateClimateTemperatureRange(id, -1, lower: false);
    expect(repository.commandParameters.single, {'target_temp_low': 21.0, 'target_temp_high': 26.5});
    repository.result = _result(entityId: source, stateEntityId: source,
        value: 'heat_cool', command: 'set_temperature',
        attributes: {...attrs, 'target_temp_low': 21.5, 'target_temp_high': 26.5});
    await controller.updateClimateTemperatureRange(id, 1, lower: true);
    expect(repository.commandParameters.last, {'target_temp_low': 21.5, 'target_temp_high': 26.5});
  });

  test('取消静音显式发送 false，音量根据远端状态更新', () async {
    const entityId = 'media_player.tv';
    const deviceId = 'ha::$entityId';
    final repository = _FakeHaRepository()
      ..entities = [
        _entity(
          entityId: entityId,
          domain: 'media_player',
          capabilities: ['volume_mute', 'volume_up'],
        ),
      ]
      ..permissions = [
        _permission(entityId: entityId, commands: ['volume_mute', 'volume_up']),
      ]
      ..remoteState = _state(entityId: entityId, value: 'playing');
    final controller = await _controller(repository);
    addTearDown(controller.dispose);
    await controller.toggleMediaMute(deviceId);
    expect(repository.commands, isEmpty);

    repository.remoteState = _state(
      entityId: entityId,
      value: 'playing',
      attributes: {'is_volume_muted': true, 'volume_level': 0.3},
    );
    await controller.refresh();
    repository.result = _result(
      entityId: entityId,
      stateEntityId: entityId,
      command: 'volume_mute',
      value: 'playing',
      attributes: {'is_volume_muted': false, 'volume_level': 0.3},
    );
    await controller.toggleMediaMute(deviceId);
    expect(repository.commandParameters.single, {'is_volume_muted': false});
    expect(controller.state.entityStates[deviceId]!.attributes['is_volume_muted'], isFalse);

    repository.result = _result(
      entityId: entityId,
      stateEntityId: entityId,
      command: 'volume_up',
      value: 'playing',
      attributes: {'is_volume_muted': false, 'volume_level': 0.35},
    );
    await controller.stepMediaVolume(deviceId, increase: true);
    expect(repository.commands, [NasHaCommand.volumeMute, NasHaCommand.volumeUp]);
    expect(repository.commandParameters.last, isNull);
    expect(controller.state.entityStates[deviceId]!.attributes['volume_level'], 0.35);
  });


  group('已授权场景与脚本', () {
    for (final (domain, command, label) in [
      ('scene', NasHaCommand.activateScene, '激活场景'),
      ('script', NasHaCommand.runScript, '运行脚本'),
    ]) {
      final entityId = '$domain.goodnight';
      final commandValue = nasHaCommandValue(command);
      final action = AiInventoryAction(kind: 'device_control', arguments: {
        'id': 'ha::$entityId', 'command': commandValue,
      });
      _FakeHaRepository repository() => _FakeHaRepository()
        ..entities = [_entity(entityId: entityId, domain: domain, name: '晚安')]
        ..permissions = [_permission(entityId: entityId, commands: [commandValue])]
        ..remoteState = _state(entityId: entityId, value: domain == 'scene' ? 'unknown' : 'off')
        ..result = _result(entityId: entityId, command: commandValue, withState: false);

      if (domain == 'script') {
        test('脚本状态未知时禁止执行', () async {
          final remote = repository()..remoteState = _state(entityId: entityId, value: 'unknown');
          final controller = await _controller(remote);
          addTearDown(controller.dispose);
          expect(controller.commandUnavailableReason('ha::$entityId', command: command), isNotNull);
          expect(remote.commands, isEmpty);
        });
      }

      testWidgets('$label 先确认，再显示 HA 接受回执', (tester) async {
        final remote = repository();
        final controller = await _controller(remote);
        await _pumpHome(tester, controller, screen: const SmartHomeScreen());
        final page = find.byKey(const PageStorageKey('smart-home-page'));
        await tester.scrollUntilVisible(
          find.text(label),
          200,
          scrollable: find.descendant(of: page, matching: find.byType(Scrollable)).first,
        );
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
        expect(find.text('$label 「晚安」？'), findsOneWidget);
        expect(remote.commands, isEmpty);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(remote.commands, isEmpty);
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, label));
        await tester.pumpAndSettle();
        expect(remote.commands, [command]);
        expect(find.textContaining('Home Assistant 已接受调用'), findsWidgets);
        expect(find.byType(Switch), findsNothing);
        await _unmountHome(tester);
      });

      test('助手只建议已授权的$label，接受回执不读取下游设备', () async {
        final remote = repository();
        final controller = await _controller(remote);
        addTearDown(controller.dispose);
        expect(await controller.assistantContext(), contains(commandValue));
        expect(await controller.describeAssistantCommand(action), contains('$label「晚安」'));
        expect(remote.commands, isEmpty);
        final stateReads = remote.stateReads;
        expect(await controller.executeAssistantCommand(action), contains('Home Assistant 已接受调用'));
        expect(remote.stateReads, stateReads);
        remote.commandFailure = NasApiError(
          kind: NasApiErrorKind.conflict,
          code: 'HA_COMMAND_RESULT_UNKNOWN',
          message: 'unknown',
        );
        await expectLater(controller.executeAssistantCommand(action), throwsStateError);
        expect(controller.state.commandError, contains('调用结果未知'));
        expect(remote.commands, [command, command]);
        remote.permissions = [_permission(entityId: entityId, canControl: false)];
        await controller.refresh();
        expect(await controller.assistantContext(), isNot(contains(commandValue)));
        await expectLater(controller.executeAssistantCommand(action), throwsStateError);
        expect(remote.commands, [command, command]);
      });
    }
  });

  group('助手控制的实际状态回复', () {
    const action = AiInventoryAction(kind: 'device_control', arguments: {
      'id': _deviceId, 'command': 'turn_on',
    });

    test('确认展示操作前状态，完成使用新的on回执和真实亮度', () async {
      final repository = _FakeHaRepository()
        ..entities = [_entity(name: '床头灯  灯')]
        ..result = _result(command: 'turn_on', attributes: {'brightness': 64});
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final actions = AiInventoryActionService(SettingsRepository(db),
        InventoryService(InventoryRepository(db)),
        describeDevice: controller.describeAssistantCommand,
        executeDevice: controller.executeAssistantCommand);
      final before = await actions.describe(action);
      expect(before, contains('打开「床头灯」'));
      expect(before, contains('操作前状态：已关闭'));
      expect(before, isNot(contains('未指定房间')));
      expect(before, isNot(contains(_entityId)));
      final result = await actions.executeWithResult(action, confirmedDescription: before);
      expect(result, '已打开「床头灯」。\n设备反馈：已开启（on）。\n亮度：25%。');
      expect(result, isNot(contains('off')));
      expect(result, isNot(contains('操作前')));
      expect(repository.commands, [NasHaCommand.turnOn]);
      expect(controller.state.entityStates[_deviceId]!.state, 'on');
    });

    test('回执无状态时读取一次真实状态，关闭回复也使用操作后状态', () async {
      final repository = _FakeHaRepository()
        ..entities = [_entity(areaName: '卧室')]
        ..remoteState = _state(value: 'on');
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      repository.result = _result(command: 'turn_off', withState: false);
      repository.remoteState = _state(value: 'off');
      final reads = repository.stateReads;
      final result = await controller.executeAssistantCommand(const AiInventoryAction(
        kind: 'device_control', arguments: {'id': _deviceId, 'command': 'turn_off'}));
      expect(result, '已关闭「卧室 · 客厅灯」。\n设备反馈：已关闭（off）。');
      expect(repository.commands, [NasHaCommand.turnOff]);
      expect(repository.stateReads, reads + 1);
    });

    test('显示名规范后重名才附设备标识用于确认', () async {
      final repository = _FakeHaRepository()
        ..entities = [_entity(name: '床头灯  灯'), _entity(entityId: 'light.other', name: '床头灯')]
        ..permissions = [_permission(), _permission(entityId: 'light.other')];
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      expect(await controller.describeAssistantCommand(action), contains('设备标识：$_entityId'));
      expect(repository.commands, isEmpty);
    });

    for (final failure in ['off', 'unknown', 'stale', 'wrong_state', 'wrong_receipt', 'not_accepted', 'timeout', '403']) {
      test('$failure 不能生成已打开回复，也不能自动重发', () async {
        final repository = _FakeHaRepository();
        final controller = await _controller(repository);
        addTearDown(controller.dispose);
        repository.result = _result(command: 'turn_on',
          value: failure == 'off' ? 'off' : failure == 'unknown' ? 'unknown' : 'on',
          accepted: failure != 'not_accepted',
          entityId: failure == 'wrong_receipt' ? 'light.other' : _entityId,
          stateEntityId: failure == 'wrong_state' ? 'light.other' : _entityId,
          fetchedAt: failure == 'stale' ? DateTime.now().subtract(const Duration(minutes: 6)) : null);
        if (failure == 'timeout' || failure == '403') {
          repository.commandFailure = NasApiError(kind: failure == '403'
            ? NasApiErrorKind.forbidden : NasApiErrorKind.timeout, message: '测试失败');
        }
        await expectLater(controller.executeAssistantCommand(action), throwsStateError);
        expect(repository.commands, [NasHaCommand.turnOn]);
      });
    }

    test('只读或无控制权限时不发送助手指令', () async {
      for (final readonly in [true, false]) {
        final repository = _FakeHaRepository()
          ..permissions = [_permission(canControl: readonly)];
        final controller = await _controller(repository,
          assertWritable: readonly ? () => throw StateError('NAS 离线，只能查看缓存。') : null);
        addTearDown(controller.dispose);
        await expectLater(controller.executeAssistantCommand(action), throwsStateError);
        expect(repository.commands, isEmpty);
      }
    });
  });

  group('首页 HA 控制器边界（真实控制器 + 仅测试 fake repository）', () {
    test('member 读取授权设备闭环，不调用仅 owner/admin 可用的管理测试', () async {
      final repository = _FakeHaRepository();
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      expect(repository.managementTests, 0);
      expect(repository.integrationReads, 1);
      expect(repository.entityReads, 1);
      expect(repository.permissionReads, 1);
      expect(repository.stateReads, 1);
      expect(controller.state.haStatus, HaConnectionStatus.online);
      await controller.setDevicePower(_deviceId, true);
      expect(repository.commands, [NasHaCommand.turnOn]);
      expect(controller.state.devices.single.isOn, isTrue);
      expect(controller.state.commandError, isNull);
      // Explicitly prove the fake would reject the old refresh path.
      await expectLater(repository.testIntegration('ha'), throwsA(
        isA<NasApiError>().having((error) => error.statusCode, 'statusCode', 403),
      ));
    });

    for (final status in [
      NasHaIntegrationStatus.unknown,
      NasHaIntegrationStatus.unavailable,
      NasHaIntegrationStatus.invalidCredentials,
    ]) {
      test('member 不因历史 ${status.name} 管理状态阻断当前成功的实体读取', () async {
        final repository = _FakeHaRepository()..integrationStatus = status;
        final controller = await _controller(repository);
        addTearDown(controller.dispose);
        expect(repository.managementTests, 0);
        expect(repository.stateReads, 1);
        expect(controller.state.haStatus, HaConnectionStatus.online);
        await controller.setDevicePower(_deviceId, true);
        expect(repository.commands, [NasHaCommand.turnOn]);
        expect(controller.state.commandError, isNull);
      });
    }

    test('member 禁用集成不读取实体或发送控制', () async {
      final repository = _FakeHaRepository()
        ..integrationStatus = NasHaIntegrationStatus.disabled;
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      expect(repository.managementTests, 0);
      expect(repository.entityReads, 0);
      expect(repository.permissionReads, 0);
      expect(repository.stateReads, 0);
      expect(controller.state.haStatus, HaConnectionStatus.offline);
      await controller.setDevicePower(_deviceId, true);
      expect(repository.commands, isEmpty);
    });

    test('member 实体读取失败仅保留过期缓存，不伪报在线或发送控制', () async {
      final repository = _FakeHaRepository()..connected = false;
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      expect(repository.managementTests, 0);
      expect(repository.stateReads, 1);
      expect(controller.state.haStatus, HaConnectionStatus.stale);
      expect(controller.state.entityStates, isEmpty);
      expect(controller.state.devices.single.isReachable, isFalse);
      await controller.setDevicePower(_deviceId, true);
      expect(repository.commands, isEmpty);
    });

    for (final response in ['stale', 'wrong_entity']) {
      test('member 历史 unknown 状态下 $response 回执不能伪报在线或控制', () async {
        final repository = _FakeHaRepository()
          ..integrationStatus = NasHaIntegrationStatus.unknown
          ..remoteState = response == 'stale'
              ? _state(fetchedAt: DateTime.now().toUtc().subtract(const Duration(minutes: 6)))
              : _state(entityId: 'light.other');
        final controller = await _controller(repository);
        addTearDown(controller.dispose);
        expect(repository.managementTests, 0);
        expect(repository.stateReads, 1);
        expect(controller.state.haStatus, HaConnectionStatus.stale);
        expect(controller.state.devices.single.isReachable, isFalse);
        await controller.setDevicePower(_deviceId, true);
        expect(repository.commands, isEmpty);
      });
    }

    test('member 实时状态端点 403 不借用管理权限或保留可控缓存', () async {
      final repository = _FakeHaRepository()
        ..fetchFailure = NasApiError(kind: NasApiErrorKind.forbidden,
          statusCode: 403, message: 'entity is not visible to this member');
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      expect(repository.managementTests, 0);
      expect(controller.state.haStatus, HaConnectionStatus.stale);
      expect(controller.state.accessDeniedEntityIds, contains(_deviceId));
      await controller.setDevicePower(_deviceId, true);
      expect(repository.commands, isEmpty);
    });

    test('member 无可见实体时不以空状态集合伪报 HA 在线', () async {
      final repository = _FakeHaRepository()
        ..permissions = [_permission(role: 'owner')];
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      expect(repository.managementTests, 0);
      expect(repository.permissionReads, 1);
      expect(repository.stateReads, 0);
      expect(controller.state.devices, isEmpty);
      expect(controller.state.haStatus, HaConnectionStatus.stale);
      expect(controller.state.message, contains('无法确认'));
      await controller.setDevicePower(_deviceId, true);
      expect(repository.commands, isEmpty);
    });

    test('NAS 缓存只读时不能凭旧 HA 状态发出控制命令', () async {
      final repository=_FakeHaRepository();
      final controller=await _controller(repository,assertWritable:()=>throw StateError('NAS 离线，只能查看缓存。'));
      addTearDown(controller.dispose);
      await controller.setDevicePower(_deviceId,true);
      expect(repository.commands,isEmpty);
      expect(controller.state.commandError,contains('只能查看缓存'));
    });

    for (final role in ['owner', 'admin']) {
      test('$role 使用管理连接测试并仅按自身白名单控制', () async {
        final repository = _FakeHaRepository()
          ..permissions = [_permission(role: role)];
        final controller = await _controller(repository, role: role);
        addTearDown(controller.dispose);
        expect(repository.managementTests, 1);
        expect(repository.entityReads, 1);
        expect(repository.permissionReads, 1);
        expect(repository.stateReads, 1);
        expect(controller.state.haStatus, HaConnectionStatus.online);
        await controller.setDevicePower(_deviceId, true);
        expect(repository.commands, [NasHaCommand.turnOn]);
        expect(controller.state.commandError, isNull);
      });

      test('$role 管理连接测试失败不继续读取或发送控制', () async {
        final repository = _FakeHaRepository()
          ..permissions = [_permission(role: role)]
          ..connected = false;
        final controller = await _controller(repository, role: role);
        addTearDown(controller.dispose);
        expect(repository.managementTests, 1);
        expect(repository.entityReads, 0);
        expect(repository.permissionReads, 0);
        expect(repository.stateReads, 0);
        expect(controller.state.haStatus, HaConnectionStatus.offline);
        await controller.setDevicePower(_deviceId, true);
        expect(repository.commands, isEmpty);
      });
    }

    test('admin 管理权限不等于设备控制权限，不能借用 owner 的设备 grant', () async {
      final repository = _FakeHaRepository()
        ..permissions = [_permission(role: 'owner'), _permission(role: 'admin', canControl: false)];
      final controller = await _controller(repository, role: 'admin');
      addTearDown(controller.dispose);
      expect(repository.managementTests, 1);
      expect(controller.state.devices, hasLength(1));
      await controller.setDevicePower(_deviceId, true);
      expect(repository.commands, isEmpty);
      expect(controller.state.commandError, contains('权限'));
    });

    test('typed toggle；等待 NAS 回执，不乐观翻转；同步拒绝重复提交', () async {
      final repository = _FakeHaRepository();
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      repository.pendingCommand = Completer<NasHaCommandResult>();
      final request = controller.toggleDevice(_deviceId);
      expect(controller.state.isCommandLoading, isTrue);
      expect(controller.state.devices.single.isOn, isFalse);
      await controller.toggleDevice(_deviceId);
      final refreshCalls = repository.integrationReads;
      await controller.refresh();
      expect(repository.integrationReads, refreshCalls);
      expect(repository.commands, [NasHaCommand.toggle]);
      expect(repository.commandTargets, ['ha::$_entityId']);
      expect(repository.requestIds.single, isNotEmpty);
      repository.pendingCommand!.complete(_result());
      await request;
      expect(controller.state.devices.single.isOn, isTrue);
      expect(controller.state.isCommandLoading, isFalse);
      expect(controller.state.commandError, isNull);
      expect(controller.state.entityStates[_deviceId]!.state, 'on');
    });

    for (final domain in ['climate', 'media_player']) {
      for (final initiallyOn in [false, true]) {
        test('$domain 无 toggle 能力时使用明确的 ${initiallyOn ? 'turn_off' : 'turn_on'}', () async {
          final entityId = '$domain.test';
          final repository = _FakeHaRepository()
            ..entities = [_entity(entityId: entityId, domain: domain, capabilities: ['turn_on', 'turn_off'])]
            ..permissions = [_permission(entityId: entityId, commands: ['turn_on', 'turn_off'])]
            ..remoteState = _state(entityId: entityId, value: initiallyOn ? (domain == 'climate' ? 'cool' : 'playing') : 'off')
            ..result = _result(entityId: entityId, stateEntityId: entityId,
              command: initiallyOn ? 'turn_off' : 'turn_on', value: initiallyOn ? 'off' : 'on');
          final controller = await _controller(repository);
          addTearDown(controller.dispose);
          final id = 'ha::$entityId';
          final target = !controller.state.devices.single.isOn;
          expect(target, !initiallyOn);
          expect(controller.powerUnavailableReason(id, turnOn: target), isNull);
          await controller.setDevicePower(id, target);
          expect(repository.commands, [initiallyOn ? NasHaCommand.turnOff : NasHaCommand.turnOn]);
          expect(controller.state.devices.single.isOn, !initiallyOn);
          expect(controller.state.commandError, isNull);
        });
      }
    }

    test('暂停的电视仍有电源，关闭操作为 turn_off 而非 turn_on', () async {
      const entityId = 'media_player.tv';
      final repository = _FakeHaRepository()
        ..entities = [_entity(entityId: entityId, domain: 'media_player', capabilities: ['turn_on', 'turn_off'])]
        ..permissions = [_permission(entityId: entityId, commands: ['turn_on', 'turn_off'])]
        ..remoteState = _state(entityId: entityId, value: 'paused');
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      expect(controller.state.devices.single.isOn, isTrue);
      await controller.setDevicePower('ha::$entityId', !controller.state.devices.single.isOn);
      expect(repository.commands, [NasHaCommand.turnOff]);
    });

    test('power 预检检查目标权限，不因有 toggle 或反方向授权就允许', () async {
      final repository = _FakeHaRepository()
        ..permissions = [_permission(commands: ['turn_off', 'toggle'])];
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      expect(controller.powerUnavailableReason(_deviceId, turnOn: true), contains('权限'));
      await controller.setDevicePower(_deviceId, true);
      expect(repository.commands, isEmpty);
      expect(controller.state.commandError, contains('turn_on'));
    });

    test('power 预检检查目标 capability，不因另一方向能力就允许', () async {
      final repository = _FakeHaRepository()
        ..entities = [_entity(capabilities: ['turn_off'])];
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      expect(controller.powerUnavailableReason(_deviceId, turnOn: true), contains('不支持'));
      await controller.setDevicePower(_deviceId, true);
      expect(repository.commands, isEmpty);
    });

    test('明确的 power 操作进行中不会因再次点击而发送第二条命令', () async {
      final repository = _FakeHaRepository();
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      repository.pendingCommand = Completer<NasHaCommandResult>();
      final request = controller.setDevicePower(_deviceId, true);
      await controller.setDevicePower(_deviceId, true);
      await controller.setDevicePower(_deviceId, false);
      expect(repository.commands, [NasHaCommand.turnOn]);
      expect(controller.state.devices.single.isOn, isFalse);
      repository.pendingCommand!.complete(_result(command: 'turn_on'));
      await request;
      expect(controller.state.devices.single.isOn, isTrue);
    });

    test('accepted 不等于已翻转：以回执中的实际 off 状态为准', () async {
      final repository = _FakeHaRepository()..result = _result(value: 'off');
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      await controller.toggleDevice(_deviceId);
      expect(repository.commands, [NasHaCommand.toggle]);
      expect(controller.state.devices.single.isOn, isFalse);
      expect(controller.state.commandError, isNull);
    });

    test('回执无 state 时使用真实状态查询结果，不推断开关已改变', () async {
      final repository = _FakeHaRepository()..result = _result(withState: false);
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      await controller.toggleDevice(_deviceId);
      expect(repository.stateReads, 2);
      expect(controller.state.devices.single.isOn, isFalse);
      expect(controller.state.commandError, isNull);
    });

    test('回执无 state 时等待真实状态查询；查询失败不伪成功', () async {
      final repository = _FakeHaRepository()..result = _result(withState: false);
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      repository.fetchFailure = NasApiError(
        kind: NasApiErrorKind.network, message: 'network unavailable',
      );
      await controller.toggleDevice(_deviceId);
      expect(repository.stateReads, 2);
      expect(controller.state.devices.single.isOn, isFalse);
      expect(controller.state.commandError, contains('未确认成功'));
      expect(controller.state.isCommandLoading, isFalse);
    });

    for (final kind in [
      NasApiErrorKind.forbidden,
      NasApiErrorKind.unauthorized,
      NasApiErrorKind.timeout,
      NasApiErrorKind.server,
      NasApiErrorKind.conflict,
    ]) {
      test('${kind.name} 不改变本地开关状态并保留错误', () async {
        final repository = _FakeHaRepository()
          ..commandFailure = NasApiError(kind: kind, message: 'test failure');
        final controller = await _controller(repository);
        addTearDown(controller.dispose);
        await controller.toggleDevice(_deviceId);
        expect(controller.state.devices.single.isOn, isFalse);
        expect(controller.state.commandError, isNotNull);
        expect(controller.state.isCommandLoading, isFalse);
        if (kind == NasApiErrorKind.forbidden || kind == NasApiErrorKind.unauthorized) {
          await controller.toggleDevice(_deviceId);
          expect(repository.commands, hasLength(1));
          expect(controller.commandUnavailableReason(_deviceId), contains('权限'));
        }
      });
    }

    test('命令限流保留等待秒数且不翻转设备状态', () async {
      final repository = _FakeHaRepository()
        ..commandFailure = NasApiError(
          kind: NasApiErrorKind.rateLimited,
          message: '请求过于频繁，请在 17 秒后重试。',
        );
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      await controller.toggleDevice(_deviceId);
      expect(controller.state.devices.single.isOn, isFalse);
      expect(controller.state.commandError, contains('17 秒'));
    });

    test('服务端 HA_UNSUPPORTED_COMMAND 给出明确错误', () async {
      final repository = _FakeHaRepository()
        ..commandFailure = NasApiError(
          kind: NasApiErrorKind.validation,
          code: 'HA_UNSUPPORTED_COMMAND',
          message: 'unsupported',
        );
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      await controller.toggleDevice(_deviceId);
      expect(controller.state.commandError, contains('不支持此命令'));
      expect(controller.state.devices.single.isOn, isFalse);
    });

    for (final response in <String, NasHaCommandResult>{
      'NAS 未接受': _result(accepted: false),
      '错误实体回执': _result(entityId: 'light.other'),
      '错误命令回执': _result(command: 'turn_off'),
      '错误实体状态': _result(stateEntityId: 'light.other'),
    }.entries) {
      test('${response.key} 不写入其他实体或伪成功', () async {
        final repository = _FakeHaRepository()..result = response.value;
        final controller = await _controller(repository);
        addTearDown(controller.dispose);
        await controller.toggleDevice(_deviceId);
        expect(controller.state.devices.single.isOn, isFalse);
        expect(controller.state.entityStates[_deviceId]!.state, 'off');
        expect(controller.state.commandError, isNotNull);
        expect(controller.state.isCommandLoading, isFalse);
      });
    }

    final forbiddenCases = <String, _FakeHaRepository Function()>{
      'NAS 未配置': () => _FakeHaRepository()..configured = false,
      'NAS 未登录': () => _FakeHaRepository()..signedIn = false,
      'HA 未配置': () => _FakeHaRepository()..hasIntegration = false,
      'HA 离线': () => _FakeHaRepository()..connected = false,
      '无权限': () => _FakeHaRepository()..permissions = [_permission(canControl: false)],
      '无 whitelist': () => _FakeHaRepository()..permissions = [],
      '禁止查看': () => _FakeHaRepository()..permissions = [_permission(canView: false)],
      '只允许 turn_on': () => _FakeHaRepository()
        ..permissions = [_permission(commands: ['turn_on'])],
      '设备不可控制': () => _FakeHaRepository()
        ..entities = [_entity(controllable: false)],
      'unsupported capability': () => _FakeHaRepository()
        ..entities = [_entity(capabilities: ['brightness'])],
      '状态过期': () => _FakeHaRepository()
        ..remoteState = _state(fetchedAt: DateTime.now().toUtc().subtract(const Duration(minutes: 6))),
      '设备处于恢复状态': () => _FakeHaRepository()
        ..remoteState = _state(attributes: {'restored': true}),
      '设备 unavailable': () => _FakeHaRepository()..remoteState = _state(value: 'unavailable'),
      '设备 unknown': () => _FakeHaRepository()..remoteState = _state(value: 'unknown'),
      '初次读取错配实体': () => _FakeHaRepository()..remoteState = _state(entityId: 'light.other'),
      '仅有 owner 权限不能借用': () => _FakeHaRepository()
        ..permissions = [_permission(role: 'owner')],
      'member 拒绝不能借用 owner grant': () => _FakeHaRepository()
        ..permissions = [_permission(role: 'owner'), _permission(canControl: false)],
    };
    for (final scenario in forbiddenCases.entries) {
      test('${scenario.key} 不提交任何命令', () async {
        final repository = scenario.value();
        final controller = await _controller(repository);
        addTearDown(controller.dispose);
        expect(controller.commandUnavailableReason(_deviceId), isNotNull);
        await controller.toggleDevice(_deviceId);
        expect(repository.commands, isEmpty);
        expect(controller.state.commandError, isNotNull);
        expect(controller.state.isCommandLoading, isFalse);
      });
    }

    test('未知当前 role 不猜测授权', () async {
      final repository = _FakeHaRepository();
      final controller = await _controller(repository, role: null);
      addTearDown(controller.dispose);
      await controller.toggleDevice(_deviceId);
      expect(repository.commands, isEmpty);
      expect(controller.state.commandError, contains('权限'));
    });

    for (final (domain, value) in [('lock', 'locked'), ('cover', 'closed')]) {
      test('$domain 已授权状态可见，上游误报开关能力也不允许控制', () async {
        final entityId = '$domain.test';
        final id = 'ha::$entityId';
        final entity = _entity(entityId: entityId, domain: domain);
        final repository = _FakeHaRepository()
          ..entities = [entity]
          ..permissions = [_permission(entityId: entityId)]
          ..remoteState = _state(entityId: entityId, value: value);
        final controller = await _controller(repository);
        addTearDown(controller.dispose);

        final card = controller.state.devices.single;
        expect(card.id, id);
        expect(card.hasPower, isFalse);
        expect(card.functions.single.hasPower, isFalse);
        expect(controller.state.entityStates[id]?.state, value);
        expect(controller.grantableCommands(entity), isEmpty);
        for (final turnOn in [true, false]) {
          expect(controller.powerUnavailableReason(id, turnOn: turnOn), contains('不支持'));
          await controller.setDevicePower(id, turnOn);
        }
        await controller.toggleDevice(id);
        expect(repository.commands, isEmpty);
        expect(controller.state.commandError, contains('不支持'));
      });
    }

    for (final domain in ['scene', 'script', 'alarm_control_panel']) {
      test('$domain 即使上游标记可控也不扩展为 toggle', () async {
        final entityId = '$domain.test';
        final repository = _FakeHaRepository()
          ..entities = [_entity(entityId: entityId, domain: domain)]
          ..permissions = [_permission(entityId: entityId)]
          ..remoteState = _state(entityId: entityId);
        final controller = await _controller(repository);
        addTearDown(controller.dispose);
        expect(controller.state.devices, isEmpty);
        await controller.toggleDevice('ha::$entityId');
        expect(repository.commands, isEmpty);
        expect(controller.state.commandError, contains('不支持'));
      });
    }

    test('返回过期状态保留真实值但提示并阻止再次操作', () async {
      final repository = _FakeHaRepository()
        ..result = _result(fetchedAt: DateTime.now().toUtc().subtract(const Duration(minutes: 6)));
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      await controller.toggleDevice(_deviceId);
      expect(controller.state.haStatus, HaConnectionStatus.stale);
      expect(controller.state.message, contains('已过期'));
      await controller.toggleDevice(_deviceId);
      expect(repository.commands, hasLength(1));
    });

    test('刷新失败后保留最近设备值但禁止继续发命令', () async {
      final repository = _FakeHaRepository();
      final controller = await _controller(repository);
      addTearDown(controller.dispose);
      repository.integrationFailure = NasApiError(
        kind: NasApiErrorKind.network, message: 'NAS unavailable',
      );
      await controller.refresh();
      expect(controller.state.nasOnline, isFalse);
      expect(controller.state.devices.single.isOn, isFalse);
      await controller.toggleDevice(_deviceId);
      expect(repository.commands, isEmpty);
      expect(controller.state.commandError, isNotNull);
    });

    test('控制器销毁后的迟到回执安全忽略', () async {
      final repository = _FakeHaRepository();
      final controller = await _controller(repository);
      repository.pendingCommand = Completer<NasHaCommandResult>();
      final request = controller.toggleDevice(_deviceId);
      controller.dispose();
      repository.pendingCommand!.complete(_result());
      await expectLater(request, completes);
    });
  });

  group('共享家居页面集成', () {
    testWidgets('房间标签只筛选实际授权设备，并可返回全部', (tester) async {
      const bedroomEntity = 'light.bedroom';
      final repository = _FakeHaRepository()
        ..entities = [
          _entity(name: '客厅主灯', areaName: '客厅'),
          _entity(entityId: bedroomEntity, name: '卧室灯', areaName: '卧室'),
        ]
        ..permissions = [
          _permission(),
          _permission(entityId: bedroomEntity),
        ];
      final controller = await _controller(repository);
      await _pumpHome(tester, controller, screen: const SmartHomeScreen());
      expect(find.text('客厅主灯'), findsOneWidget);
      expect(find.text('卧室灯'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('smart-home-room-卧室')));
      await tester.pumpAndSettle();
      expect(find.text('卧室灯'), findsOneWidget);
      expect(find.text('客厅主灯'), findsNothing);
      expect(repository.commands, isEmpty);

      await tester.tap(find.byKey(const ValueKey('smart-home-room-all')));
      await tester.pumpAndSettle();
      expect(find.text('客厅主灯'), findsOneWidget);
      expect(find.text('卧室灯'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _unmountHome(tester);
    });

    testWidgets('未分区设备按真实房间显示并沿用远端控制回执', (tester) async {
      final repository = _FakeHaRepository();
      final controller = await _controller(repository);
      await _pumpHome(tester, controller, screen: const SmartHomeScreen());
      expect(controller.state.devices.single.room, '未分区');
      final power = find.byKey(const ValueKey('smart-home-power-$_deviceId'));
      expect(power, findsOneWidget);
      expect(tester.widget<Switch>(power).onChanged, isNotNull);
      await tester.ensureVisible(power);
      await tester.pump();
      expect(power.hitTestable(), findsOneWidget);
      await tester.tap(power);
      await tester.pumpAndSettle();
      expect(repository.commands, [NasHaCommand.turnOn]);
      expect(controller.state.devices.single.isOn, isTrue);
      expect(tester.takeException(), isNull);
      await _unmountHome(tester);
    });

    for (final allowed in [true, false]) {
      testWidgets('关灯且亮度未上报时按能力保留滑杆，授权=$allowed', (tester) async {
        await tester.binding.setSurfaceSize(const Size(420, 1000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final repository = _FakeHaRepository()
          ..entities = [_entity(capabilities: ['on_off', 'brightness'])]
          ..permissions = [_permission(commands: ['turn_on', if (allowed) 'set_brightness'])]
          ..remoteState = _state(attributes: {if (allowed) 'brightness': null})
          ..result = _result(command: 'set_brightness', attributes: {'brightness_pct': 1});
        final controller = await _controller(repository);
        await _pumpHome(tester, controller, screen: const SmartHomeScreen());
        await _openControlSheet(tester, _deviceId);
        expect(find.text('亮度未上报'), findsOneWidget);
        expect(find.text('当前亮度: 0%'), findsNothing);
        final slider = tester.widget<Slider>(find.byType(Slider));
        expect(slider.onChanged != null, allowed);
        if (allowed) {
          slider.onChanged!(1);
          expect(repository.commands, isEmpty);
          slider.onChangeEnd!(1);
          await tester.pumpAndSettle();
          expect(repository.commands, [NasHaCommand.setBrightness]);
          expect(find.text('当前亮度: 1%'), findsOneWidget);
        } else {
          expect(repository.commands, isEmpty);
        }
        await _unmountHome(tester);
      });
    }

    testWidgets('同一灯卡用主灯读数绘制亮度和色温，不依赖未知的附属实体', (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const attrs = <String, dynamic>{
        'supported_color_modes': ['hs', 'color_temp'],
        'min_color_temp_kelvin': 2700,
        'max_color_temp_kelvin': 6500,
        'color_temp_kelvin': 4200,
        'brightness_pct': 60,
        'hs_color': [140, 70],
        'effect': 'Reading',
        'effect_list': ['Reading', 'Sunset'],
      };
      final repository = _FakeHaRepository()
        ..entities = [
          _entity(entityId: 'number.aux_brightness', domain: 'number', name: '附属亮度',
            deviceId: 'bed', controllable: false, capabilities: const []),
          _entity(deviceId: 'bed', capabilities: [
            'on_off', 'brightness', 'set_color_temp', 'set_light_color', 'set_light_effect',
          ]),
        ]
        ..permissions = [
          _permission(entityId: 'number.aux_brightness', canControl: false, commands: const []),
          _permission(commands: ['turn_on', 'turn_off', 'set_brightness', 'set_color_temp', 'set_light_effect']),
        ]
        ..readings = {
          'number.aux_brightness': _state(entityId: 'number.aux_brightness', value: 'unknown'),
          _entityId: _state(value: 'on', attributes: attrs),
        }
        ..result = _result(command: 'set_light_effect',
          attributes: {...attrs, 'effect': 'Sunset'});
      final controller = await _controller(repository);
      await _pumpHome(tester, controller, screen: const SmartHomeScreen());
      await _openControlSheet(tester, _deviceId);
      final temperature = find.byKey(const ValueKey('color-temperature-$_deviceId'));
      final slider = find.descendant(of: temperature, matching: find.byType(Slider));
      final sunset = find.widgetWithText(ChoiceChip, 'Sunset');
      expect(controller.state.devices, hasLength(1));
      expect(find.text('色温 · 4200 K'), findsOneWidget);
      expect(find.text('当前亮度: 60%'), findsOneWidget);
      final brightness = find.descendant(
        of: find.byKey(const ValueKey(_deviceId)), matching: find.byType(Slider),
      );
      expect(tester.widget<Slider>(brightness).onChanged, isNotNull);
      expect(controller.state.accessDeniedEntityIds, isEmpty);
      expect(find.text('其他设备数据'), findsOneWidget);
      expect(find.text('颜色 · 140° / 70%'), findsOneWidget);
      expect(find.text('应用颜色'), findsNothing);
      expect(tester.widget<Slider>(slider).onChangeEnd, isNotNull);
      repository.result = _result(command: 'set_brightness', value: 'on',
        attributes: {...attrs, 'brightness_pct': 78});
      tester.widget<Slider>(brightness).onChangeEnd!(78);
      await tester.pumpAndSettle();
      expect(find.text('当前亮度: 78%'), findsOneWidget);
      repository.result = _result(command: 'set_color_temp', value: 'on',
        attributes: {...attrs, 'brightness_pct': 78, 'color_temp_kelvin': 3500});
      tester.widget<Slider>(slider).onChangeEnd!(3500);
      await tester.pumpAndSettle();
      expect(find.text('色温 · 3500 K'), findsOneWidget);
      repository.result = _result(command: 'set_light_effect', value: 'on',
        attributes: {...attrs, 'effect': 'Sunset'});
      await tester.ensureVisible(sunset);
      await tester.tap(sunset);
      await tester.pumpAndSettle();
      expect(repository.commands, [
        NasHaCommand.setBrightness, NasHaCommand.setColorTemp, NasHaCommand.setLightEffect,
      ]);
      expect(repository.commandTargets, everyElement(_deviceId));
      expect(repository.commandParameters, [
        {'brightness': 78}, {'color_temp_kelvin': 3500}, {'effect': 'Sunset'},
      ]);

      repository.permissions = [
        _permission(entityId: 'number.aux_brightness', canControl: false, commands: const []),
        _permission(commands: ['turn_on', 'turn_off', 'set_color_temp']),
      ];
      repository.readings[_entityId] = _state(value: 'on', attributes: {...attrs, 'effect': 'Sunset'});
      await controller.refresh();
      await tester.pumpAndSettle();
      expect(tester.widget<ChoiceChip>(sunset).selected, isTrue);
      expect(tester.widget<ChoiceChip>(sunset).onSelected, isNull);
      expect(tester.widget<Slider>(slider).onChangeEnd, isNotNull);
      expect(repository.commands, hasLength(3));
      await _unmountHome(tester);
    });

    for (final attribute in ['brightness', 'brightness_pct']) {
      testWidgets('关闭灯的 $attribute 为零时弹窗安全显示真实零亮度', (tester) async {
        await tester.binding.setSurfaceSize(const Size(420, 1000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final repository = _FakeHaRepository()
          ..entities = [_entity(areaName: '客厅')]
          ..remoteState = _state(attributes: {attribute: 0});
        final controller = await _controller(repository);
        await _pumpHome(tester, controller, screen: const SmartHomeScreen());
        await _openControlSheet(tester, _deviceId);
        expect(controller.state.devices.single.brightness, 0);
        expect(find.text('当前亮度: 0%'), findsOneWidget);
        final slider = tester.widget<Slider>(find.byType(Slider));
        expect(slider.value, 1);
        expect(slider.onChanged, isNull);
        expect(repository.commands, isEmpty);
        expect(tester.takeException(), isNull);
        await _unmountHome(tester);
      });
    }

    testWidgets('关灯回执亮度变为零时 Consumer 重建不触发 Slider 越界', (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final repository = _FakeHaRepository()
        ..entities = [_entity(areaName: '客厅')]
        ..remoteState = _state(value: 'on', attributes: {'brightness_pct': 60})
        ..result = _result(command: 'turn_off', value: 'off', attributes: {'brightness_pct': 0});
      final controller = await _controller(repository);
      await _pumpHome(tester, controller, screen: const SmartHomeScreen());
      await _openControlSheet(tester, _deviceId);
      expect(find.text('当前亮度: 60%'), findsOneWidget);
      final power = find.byKey(const ValueKey('smart-home-sheet-power-$_deviceId'));
      await tester.tap(find.descendant(of: power, matching: find.byType(Switch)));
      await tester.pumpAndSettle();
      expect(repository.commands, [NasHaCommand.turnOff]);
      expect(controller.state.devices.single.brightness, 0);
      expect(tester.widget<SwitchListTile>(power).value, isFalse);
      expect(find.text('当前亮度: 0%'), findsOneWidget);
      expect(tester.widget<Slider>(find.byType(Slider)).value, 1);
      expect(tester.widget<Slider>(find.byType(Slider)).onChanged, isNull);
      expect(tester.takeException(), isNull);
      await _unmountHome(tester);
    });

    for (final failure in ['403', 'timeout', 'mismatched_receipt']) {
      testWidgets('弹窗内显示 $failure 的真实失败反馈，不翻转设备状态', (tester) async {
        await tester.binding.setSurfaceSize(const Size(420, 1000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final repository = _FakeHaRepository()..entities = [_entity(areaName: '客厅')];
        if (failure == 'mismatched_receipt') {
          repository.result = _result(command: 'turn_off');
        } else {
          repository.commandFailure = NasApiError(
            kind: failure == '403' ? NasApiErrorKind.forbidden : NasApiErrorKind.timeout,
            statusCode: failure == '403' ? 403 : null,
            message: 'test failure',
          );
        }
        final controller = await _controller(repository);
        await _pumpHome(tester, controller, screen: const SmartHomeScreen());
        await _openControlSheet(tester, _deviceId);
        final power = find.byKey(const ValueKey('smart-home-sheet-power-$_deviceId'));
        await tester.tap(find.descendant(of: power, matching: find.byType(Switch)));
        await tester.pumpAndSettle();
        expect(repository.commands, [NasHaCommand.turnOn]);
        expect(tester.widget<SwitchListTile>(power).value, isFalse);
        final error = controller.state.commandError!;
        final feedback = find.descendant(of: power, matching: find.textContaining(error));
        // Finding text in the obscured scaffold is insufficient: feedback
        // must be on the sheet, inside the viewport, and hit-testable.
        expect(feedback.hitTestable(), findsOneWidget);
        final sheetRect = tester.getRect(find.byType(BottomSheet));
        final feedbackRect = tester.getRect(feedback);
        expect(sheetRect.contains(feedbackRect.topLeft), isTrue);
        expect(sheetRect.contains(feedbackRect.bottomRight), isTrue);
        final viewport = Offset.zero & const Size(420, 1000);
        expect(viewport.contains(feedbackRect.topLeft), isTrue);
        expect(viewport.contains(feedbackRect.bottomRight), isTrue);
        expect(tester.widget<SwitchListTile>(power).isThreeLine, isTrue);
        expect(error, contains(failure == '403' ? '没有权限' : '未确认成功'));
        expect(controller.state.entityStates[_deviceId]!.state, 'off');
        if (failure == '403') {
          expect(tester.widget<SwitchListTile>(power).onChanged, isNull);
        }
        expect(tester.takeException(), isNull);
        await _unmountHome(tester);
      });
    }

    for (final removal in ['removed', 'permission_revoked', 'logout']) {
      testWidgets('弹窗打开期间 $removal 后关闭，不保留旧设备快照', (tester) async {
        await tester.binding.setSurfaceSize(const Size(420, 1000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final repository = _FakeHaRepository()..entities = [_entity(areaName: '客厅')];
        final controller = await _controller(repository);
        await _pumpHome(tester, controller, screen: const SmartHomeScreen());
        await _openControlSheet(tester, _deviceId);
        final power = find.byKey(const ValueKey('smart-home-sheet-power-$_deviceId'));
        expect(power, findsOneWidget);
        if (removal == 'logout') {
          repository.signedIn = false;
        } else if (removal == 'permission_revoked') {
          repository.permissions = [];
        } else {
          repository.entities = [];
        }
        await controller.refresh();
        await tester.pumpAndSettle();
        expect(power, findsNothing);
        expect(find.byType(BottomSheet), findsNothing);
        expect(controller.state.devices, isEmpty);
        await controller.setDevicePower(_deviceId, true);
        expect(repository.commands, isEmpty);
        expect(tester.takeException(), isNull);
        await _unmountHome(tester);
      });
    }

    testWidgets('控制器替换后关闭弹窗，旧控制器迟到回执不会污染新账号', (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final repository = _FakeHaRepository()..entities = [_entity(areaName: '客厅')];
      final controller = await _controller(repository);
      final replacementRepository = _FakeHaRepository()..signedIn = false;
      final replacement = await _controller(replacementRepository);
      final source = StateProvider<SmartHomeController>((ref) => controller);
      await _pumpHome(tester, controller, screen: const SmartHomeScreen(), controllerSource: source);
      await _openControlSheet(tester, _deviceId);
      final power = find.byKey(const ValueKey('smart-home-sheet-power-$_deviceId'));
      repository.pendingCommand = Completer<NasHaCommandResult>();
      await tester.tap(find.descendant(of: power, matching: find.byType(Switch)));
      await tester.pump();
      expect(repository.commands, [NasHaCommand.turnOn]);
      final container = ProviderScope.containerOf(tester.element(find.byType(SmartHomeScreen)));
      container.read(source.notifier).state = replacement;
      await tester.pumpAndSettle();
      expect(power, findsNothing);
      expect(find.byType(BottomSheet), findsNothing);
      repository.pendingCommand!.complete(_result(command: 'turn_on'));
      await tester.pumpAndSettle();
      expect(replacement.state.devices, isEmpty);
      expect(replacement.state.commandError, isNull);
      expect(replacementRepository.commands, isEmpty);
      expect(tester.takeException(), isNull);
      await _unmountHome(tester);
    });

    testWidgets('电视卡片使用明确 power 命令，回执期间禁用并保持真实状态', (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const entityId = 'media_player.tv';
      final repository = _FakeHaRepository()
        ..entities = [_entity(entityId: entityId, domain: 'media_player',
          areaName: '客厅', capabilities: ['turn_on', 'turn_off'])]
        ..permissions = [_permission(entityId: entityId, commands: ['turn_on', 'turn_off'])]
        ..remoteState = _state(entityId: entityId);
      final controller = await _controller(repository);
      await _pumpHome(tester, controller, screen: const SmartHomeScreen());
      final power = find.byKey(const ValueKey('smart-home-power-ha::$entityId'));
      await tester.ensureVisible(power);
      repository.pendingCommand = Completer<NasHaCommandResult>();
      await tester.tap(power);
      await tester.pump();
      expect(repository.commands, [NasHaCommand.turnOn]);
      expect(tester.widget<Switch>(power).value, isFalse);
      expect(tester.widget<Switch>(power).onChanged, isNull);
      repository.pendingCommand!.complete(_result(
        entityId: entityId, stateEntityId: entityId, command: 'turn_on',
      ));
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(power).value, isTrue);
      expect(tester.takeException(), isNull);
      await _unmountHome(tester);
    });

    testWidgets('控制面板跟随回执刷新并禁用设备不支持的音量操作', (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const entityId = 'media_player.tv';
      final repository = _FakeHaRepository()
        ..entities = [_entity(entityId: entityId, domain: 'media_player',
          areaName: '客厅', capabilities: ['turn_on', 'turn_off'])]
        ..permissions = [_permission(entityId: entityId, commands: ['turn_on', 'turn_off'])]
        ..remoteState = _state(entityId: entityId);
      final controller = await _controller(repository);
      await _pumpHome(tester, controller, screen: const SmartHomeScreen());
      await _openControlSheet(tester, 'ha::$entityId');
      final sheetPower = find.byKey(const ValueKey('smart-home-sheet-power-ha::$entityId'));
      repository.pendingCommand = Completer<NasHaCommandResult>();
      await tester.tap(find.descendant(of: sheetPower, matching: find.byType(Switch)));
      await tester.pump();
      expect(tester.widget<SwitchListTile>(sheetPower).onChanged, isNull);
      expect(tester.widget<SwitchListTile>(sheetPower).value, isFalse);
      repository.pendingCommand!.complete(_result(
        entityId: entityId, stateEntityId: entityId, command: 'turn_on',
      ));
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(sheetPower).value, isTrue);
      final volumeUp = find.widgetWithText(MomoCapsuleButton, '音量 +');
      expect(tester.widget<MomoCapsuleButton>(volumeUp).onPressed, isNull);
      expect(repository.commands, [NasHaCommand.turnOn]);
      expect(tester.takeException(), isNull);
      await _unmountHome(tester);
    });
  });

  group('首页 HA 快捷卡片', () {
    testWidgets('首页卸载释放查询流，清理可重复执行', (tester) async {
      final controller = await _controller(_FakeHaRepository());
      await _pumpHome(tester, controller);
      expect(find.text('客厅灯'), findsOneWidget);
      await _unmountHome(tester);
      await _unmountHome(tester);
      expect(find.byType(HomeScreen), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('真实状态和 typed turn_on；命令完成前不翻转', (tester) async {
      final repository = _FakeHaRepository();
      final controller = await _controller(repository);
      repository.pendingCommand = Completer<NasHaCommandResult>();
      await _pumpHome(tester, controller);
      expect(find.text('家居 · 已连接'), findsOneWidget);
      expect(find.text('客厅灯'), findsOneWidget);
      expect(find.text('示例设备，未连接'), findsNothing);
      final toggle = find.byKey(const ValueKey('home-ha-toggle-$_deviceId'));
      expect(tester.widget<Switch>(toggle).value, isFalse);
      await tester.tap(toggle);
      await tester.pump();
      expect(tester.widget<Switch>(toggle).value, isFalse);
      expect(tester.widget<Switch>(toggle).onChanged, isNull);
      expect(find.text('控制请求进行中'), findsOneWidget);
      await controller.setDevicePower(_deviceId, true);
      expect(repository.commands, [NasHaCommand.turnOn]);
      repository.pendingCommand!.complete(_result(command: 'turn_on'));
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(toggle).value, isTrue);
      expect(tester.widget<Switch>(toggle).onChanged, isNotNull);
      expect(tester.takeException(), isNull);
      await _unmountHome(tester);
    });

    for (final domain in ['climate', 'media_player']) {
      for (final initiallyOn in [false, true]) {
        testWidgets('$domain 仅 turn_on/off 的真实能力仍可使用首页 Switch（初始 $initiallyOn）', (tester) async {
          final entityId = '$domain.test';
          final repository = _FakeHaRepository()
            ..entities = [_entity(entityId: entityId, domain: domain, capabilities: ['turn_on', 'turn_off'])]
            ..permissions = [_permission(entityId: entityId, commands: ['turn_on', 'turn_off'])]
            ..remoteState = _state(entityId: entityId, value: initiallyOn ? (domain == 'climate' ? 'cool' : 'playing') : 'off')
            ..result = _result(entityId: entityId, stateEntityId: entityId,
              command: initiallyOn ? 'turn_off' : 'turn_on', value: initiallyOn ? 'off' : 'on');
          final controller = await _controller(repository);
          await _pumpHome(tester, controller);
          final toggle = find.byType(Switch);
          expect(tester.widget<Switch>(toggle).value, initiallyOn);
          expect(tester.widget<Switch>(toggle).onChanged, isNotNull);
          await tester.tap(toggle);
          await tester.pumpAndSettle();
          expect(repository.commands, [initiallyOn ? NasHaCommand.turnOff : NasHaCommand.turnOn]);
          expect(tester.widget<Switch>(toggle).value, !initiallyOn);
          expect(controller.state.commandError, isNull);
          expect(tester.takeException(), isNull);
          await _unmountHome(tester);
        });
      }
    }

    testWidgets('NAS 失败显示错误，不伪成功或翻转', (tester) async {
      final repository = _FakeHaRepository()
        ..commandFailure = NasApiError(kind: NasApiErrorKind.server, message: 'offline');
      final controller = await _controller(repository);
      await _pumpHome(tester, controller);
      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);
      expect(find.textContaining('控制请求未确认成功'), findsWidgets);
      expect(find.textContaining('执行指令已下发'), findsNothing);
      expect(tester.takeException(), isNull);
      await _unmountHome(tester);
    });

    for (final scenario in <String, _FakeHaRepository Function()>{
      '未配置': () => _FakeHaRepository()..hasIntegration = false,
      '离线': () => _FakeHaRepository()..connected = false,
      '无权限': () => _FakeHaRepository()..permissions = [_permission(canControl: false)],
      '能力不支持': () => _FakeHaRepository()..entities = [_entity(capabilities: [])],
      '状态过期': () => _FakeHaRepository()
        ..remoteState = _state(fetchedAt: DateTime.now().toUtc().subtract(const Duration(minutes: 6))),
    }.entries) {
      testWidgets('${scenario.key} 不开放快捷开关，320px 卡片无布局异常', (tester) async {
        await tester.binding.setSurfaceSize(const Size(320, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final repository = scenario.value();
        final controller = await _controller(repository);
        await _pumpHome(tester, controller);
        for (final toggle in tester.widgetList<Switch>(find.byType(Switch))) {
          expect(toggle.onChanged, isNull);
          expect(toggle.value, isFalse);
        }
        if (controller.state.haStatus == HaConnectionStatus.unconfigured) {
          expect(find.text('家居 · 未接入'), findsOneWidget);
        }
        if (controller.state.devices.isEmpty) {
          expect(find.byType(Switch), findsNothing);
          expect(find.text(controller.state.message!), findsOneWidget);
        }
        expect(repository.commands, isEmpty);
        expect(tester.takeException(), isNull);
        await _unmountHome(tester);
      });
    }

    testWidgets('一个命令进行中同时禁用其他设备', (tester) async {
      const secondEntity = 'light.bedroom';
      final repository = _FakeHaRepository()
        ..entities = [_entity(), _entity(entityId: secondEntity, name: '卧室灯')]
        ..permissions = [_permission(), _permission(entityId: secondEntity)];
      final controller = await _controller(repository);
      repository.pendingCommand = Completer<NasHaCommandResult>();
      await _pumpHome(tester, controller);
      await tester.tap(find.byKey(const ValueKey('home-ha-toggle-$_deviceId')));
      await tester.pump();
      for (final toggle in tester.widgetList<Switch>(find.byType(Switch))) {
        expect(toggle.onChanged, isNull);
      }
      await controller.setDevicePower('ha::$secondEntity', true);
      expect(repository.commands, hasLength(1));
      repository.pendingCommand!.complete(_result(command: 'turn_on'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await _unmountHome(tester);
    });

    for (final domain in ['scene', 'script']) {
      for (final home in [true, false]) {
        testWidgets('${home ? '今日' : '家居'}：$domain 实体不生成演示卡片或设备开关', (tester) async {
          final entityId = '$domain.night';
          final repository = _FakeHaRepository()
            ..entities = [_entity(entityId: entityId, domain: domain)]
            ..permissions = [_permission(entityId: entityId)]
            ..remoteState = _state(entityId: entityId);
          final controller = await _controller(repository);
          await _pumpHome(tester, controller, screen: home ? const HomeScreen() : const SmartHomeScreen());
          expect(find.byType(Switch), findsNothing);
          expect(controller.state.devices, isEmpty);
          expect(find.text('常用全屋场景'), findsNothing);
          expect(find.text('晚安'), findsNothing);
          expect(repository.commands, isEmpty);
          expect(tester.takeException(), isNull);
          await _unmountHome(tester);
        });
      }
    }

    testWidgets('今日忽略旧服务/提醒模块，家居预览仍使用真实HA状态', (tester) async {
      final controller = await _controller(_FakeHaRepository());
      await _pumpHome(tester, controller, sections: ['service_status', 'reminder_details', 'smart_home_quick']);
      expect(find.text('服务状态'), findsNothing);
      expect(find.text('提醒汇总'), findsNothing);
      expect(find.text('NAS服务'), findsNothing);
      expect(find.text('HA服务'), findsNothing);
      expect(find.text('AI服务'), findsNothing);
      expect(find.text('家居 · 已连接'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _unmountHome(tester);
    });
  });
}

Future<SmartHomeController> _controller(
  _FakeHaRepository repository, {String? role = 'member', void Function()? assertWritable}
) async {
  repository.actorRole = role ?? 'member';
  final controller = SmartHomeController(repository, nasAddress: 'http://nas.local', role: role,assertWritable:assertWritable);
  await controller.refresh();
  return controller;
}

Future<void> _pumpHome(
  WidgetTester tester,
  SmartHomeController controller, {
  List<String> sections = const ['smart_home_quick'],
  Widget screen = const HomeScreen(),
  StateProvider<SmartHomeController>? controllerSource,
}) async {
  final database = AppDatabase.forTesting(NativeDatabase.memory());
  // Consumers must detach before closing their database. Native SQLite work
  // completes in the real async zone, not the Widget test's fake clock.
  addTearDown(() => tester.runAsync(database.close));
  addTearDown(() => _unmountHome(tester));
  await tester.pumpWidget(ProviderScope(
    overrides: [
      databaseProvider.overrideWithValue(database),
      smartHomeControllerProvider.overrideWith((ref) =>
          controllerSource == null ? controller : ref.watch(controllerSource)),
      nasConnectionServiceProvider.overrideWith((ref) {
        final service = _FakeNasConnectionService(database);
        ref.onDispose(service.close);
        return service;
      }),
      inventoryProvider.overrideWith((ref) => Stream.value(const <InventoryItem>[])),
      shoppingProvider.overrideWith((ref) => Stream.value(const <ShoppingEntry>[])),
      homeSectionOrderProvider.overrideWith((ref) => Stream.value(sections)),
      themeNameProvider.overrideWith((ref) => Stream.value(null)),
      aiConfigurationStatusProvider.overrideWith((ref) => Stream.value(false)),
      reminderSummaryProvider.overrideWith((ref) => const ReminderSummary(
        expired: [], expiring: [], lowStock: [],
      )),
    ],
    child: MaterialApp(home: screen),
  ));
  await tester.pumpAndSettle();
}

Future<void> _unmountHome(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  // Drift schedules zero-duration cleanup when a provider cancels its query
  // stream. Flush that task after unmount, including assertion-failure paths.
  await tester.pump(Duration.zero);
}

Future<void> _openControlSheet(WidgetTester tester, String deviceId) async {
  final cardPower = find.byKey(ValueKey('smart-home-power-$deviceId'));
  await tester.ensureVisible(cardPower);
  await tester.pump();
  final card = find.ancestor(of: cardPower, matching: find.byType(Card));
  // The redesigned card itself opens details; tap its name, clear of power.
  final name = find.descendant(of: card, matching: find.byType(Text)).first;
  await tester.ensureVisible(name);
  await tester.pump();
  expect(name.hitTestable(), findsOneWidget);
  await tester.tap(name);
  await tester.pumpAndSettle();
  expect(find.byKey(ValueKey('smart-home-sheet-power-$deviceId')), findsOneWidget);
}

NasHaEntity _entity({
  String entityId = _entityId,
  String domain = 'light',
  String name = '客厅灯',
  String? areaName,
  String? deviceId,
  bool controllable = true,
  List<String> capabilities = const ['on_off'],
  List<String> fanModes = const [],
  List<String> hvacModes = const [],
}) => NasHaEntity(
  id: 'row-$entityId', integrationId: 'ha', entityId: entityId,
  domain: domain, name: name, areaName: areaName, deviceId: deviceId,
  deviceName: deviceId == null ? null : '客厅灯',
  isVisible: true, isControllable: controllable,
  capabilities: capabilities, fanModes: fanModes, hvacModes: hvacModes, currentState: 'off',
);

NasHaEntityPermission _permission({
  String entityId = _entityId,
  String role = 'member',
  bool canControl = true,
  bool canView = true,
  List<String> commands = const ['turn_on', 'turn_off', 'toggle'],
}) => NasHaEntityPermission(
  integrationId: 'ha', entityId: entityId, role: role,
  canView: canView, canControl: canControl, allowedCommands: commands,
);

NasHaEntityState _state({
  String entityId = _entityId,
  String value = 'off',
  DateTime? fetchedAt,
  Map<String, dynamic> attributes = const {},
}) => NasHaEntityState(
  entityId: entityId, state: value, attributes: attributes,
  fetchedAt: fetchedAt ?? DateTime.now().toUtc(),
);

NasHaCommandResult _result({
  bool accepted = true,
  bool withState = true,
  String value = 'on',
  String entityId = _entityId,
  String command = 'toggle',
  String stateEntityId = _entityId,
  DateTime? fetchedAt,
  Map<String, dynamic> attributes = const {},
}) => NasHaCommandResult(
  accepted: accepted, entityId: entityId, command: command,
  executedAt: DateTime.now().toUtc(),
  state: withState ? _state(entityId: stateEntityId, value: value, fetchedAt: fetchedAt, attributes: attributes) : null,
);

// Fake integrations, credentials and responses exist only in this test file.
// No production provider uses them and no network/token storage is involved.
class _FakeHaRepository extends NasSmartHomeRepository {
  _FakeHaRepository() : super(null);

  bool configured = true;
  bool signedIn = true;
  bool hasIntegration = true;
  bool connected = true;
  String actorRole = 'member';
  NasHaIntegrationStatus integrationStatus = NasHaIntegrationStatus.healthy;
  int managementTests = 0;
  int entityReads = 0;
  int permissionReads = 0;
  int integrationReads = 0;
  int stateReads = 0;
  List<NasHaEntity> entities = [_entity()];
  List<NasHaEntityPermission> permissions = [_permission()];
  NasHaEntityState? remoteState;
  Map<String, NasHaEntityState> readings = {};
  NasHaCommandResult? result;
  NasApiError? commandFailure;
  NasApiError? fetchFailure;
  NasApiError? integrationFailure;
  Completer<NasHaCommandResult>? pendingCommand;
  final commands = <NasHaCommand>[];
  final commandParameters = <Map<String, dynamic>?>[];
  final commandTargets = <String>[];
  final requestIds = <String>[];

  @override
  bool get isConfigured => configured;
  @override
  Future<bool> restoreCredentials() async => signedIn;
  @override
  Future<List<NasHaIntegration>> listIntegrations() async {
    integrationReads++;
    if (integrationFailure != null) throw integrationFailure!;
    return hasIntegration ? [NasHaIntegration(
      id: 'ha', name: '家居', baseUrl: Uri.parse('http://ha.local:8123'),
      status: integrationStatus, createdAt: DateTime.now().toUtc(),
    )] : [];
  }
  @override
  Future<NasHaConnectionTestResult> testIntegration(String integrationId) async {
    managementTests++;
    // Match the NAS contract: member may list integrations/permissions, but
    // testing the managed HA connection requires owner/admin.
    if (actorRole != 'owner' && actorRole != 'admin') {
      throw NasApiError(
        kind: NasApiErrorKind.forbidden, statusCode: 403,
        message: 'only owner or admin can test Home Assistant integrations',
      );
    }
    return NasHaConnectionTestResult(
      connected: connected, checkedAt: DateTime.now().toUtc(),
    );
  }

  NasHaEntityPermission? _actorPermission(NasHaEntity entity) => permissions
      .where((permission) => permission.integrationId == entity.integrationId &&
          permission.entityId == entity.entityId && permission.role == actorRole)
      .firstOrNull;

  @override
  Future<List<NasHaEntity>> listEntities({String? integrationId, bool controllableOnly = false}) async {
    entityReads++;
    return entities.where((entity) {
      final permission = _actorPermission(entity);
      return (integrationId == null || entity.integrationId == integrationId) &&
          entity.isVisible && permission?.canView == true &&
          (!controllableOnly ||
              (entity.isControllable && permission?.canControl == true));
    }).toList();
  }
  @override
  Future<List<NasHaEntityPermission>> listPermissions() async {
    permissionReads++;
    // This family-level endpoint includes other roles; the client must not
    // mistake an owner's grant for the current member's permission.
    return permissions;
  }
  @override
  Future<NasHaEntityState> fetchEntityState({required String integrationId, required String entityId}) async {
    stateReads++;
    final entity = entities.where((item) => item.integrationId == integrationId &&
        item.entityId == entityId).firstOrNull;
    if (entity == null || _actorPermission(entity)?.canView != true) {
      throw NasApiError(kind: NasApiErrorKind.forbidden, statusCode: 403,
        message: 'entity is not visible to this member');
    }
    if (fetchFailure != null) throw fetchFailure!;
    if (!connected) {
      throw NasApiError(kind: NasApiErrorKind.server,
        message: 'Home Assistant state could not be read');
    }
    return readings[entityId] ?? remoteState ?? _state(entityId: entityId);
  }
  @override
  Future<NasHaCommandResult> sendCommand({
    required String integrationId,
    required String entityId,
    required NasHaCommand command,
    required String requestId,
    String? expectedEntityId,
    NasHaCommandParameters? parameters,
  }) async {
    expect(expectedEntityId, entities.firstWhere((item) => item.entityId == entityId).id);
    commands.add(command);
    commandParameters.add(parameters?.toJson());
    commandTargets.add('$integrationId::$entityId');
    requestIds.add(requestId);
    final entity = entities.where((item) => item.integrationId == integrationId &&
        item.entityId == entityId).firstOrNull;
    final permission = entity == null ? null : _actorPermission(entity);
    if (permission == null || !permission.canView || !permission.canControl ||
        !permission.allowedCommands.contains(nasHaCommandValue(command))) {
      throw NasApiError(kind: NasApiErrorKind.forbidden, statusCode: 403,
        message: 'entity command is not permitted for this member');
    }
    if (commandFailure != null) throw commandFailure!;
    if (pendingCommand != null) return pendingCommand!.future;
    return result ?? _result(
      entityId: entityId, stateEntityId: entityId, command: nasHaCommandValue(command),
    );
  }
  @override
  Future<List<NasHaConsumableGroup>> listConsumableGroups() async => [];
  @override
  Future<List<NasHaConsumableRecipe>> listConsumableRecipes() async => [];
  @override
  Future<List<NasHaLinkageRule>> listLinkageRules() async => [];
  @override
  Future<List<NasHaLinkageSuggestion>> listLinkageSuggestions({NasHaLinkageSuggestionStatus? status}) async => [];
}

class _FakeNasConnectionService extends NasConnectionService {
  _FakeNasConnectionService(AppDatabase database)
      : super(SettingsService(SettingsRepository(database)));
  @override
  Future<NasConnectionState> loadState() async =>
      const NasConnectionState(status: NasConnectionStatus.unconfigured);
}
