import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:momo_box/domain/models/ha_grant_review.dart';
import 'package:momo_box/domain/models/nas_family_device_models.dart';
import 'package:momo_box/domain/models/nas_homeassistant_models.dart';

HaGrantReview _review({String revision = 'a', bool duplicate = false, String userId = 'alice'}) =>
    HaGrantReview.fromJson('ha', userId, {
      'target': {'user_id': userId, 'role': 'member', 'nickname': '小明', 'email': 'alice@example.com'},
      'revision': revision * 64,
      'features': [
        for (final (id, card, device, name, commands, view, control) in [
          ('light.a', 'd1', '客厅灯', '主灯', ['turn_on', 'turn_off'], true, false),
          ('sensor.a', 'd1', '客厅灯', '功率', <String>[], false, false),
          ('light.b', 'd1', '客厅灯', '小灯', ['turn_on'], true, true),
          ('light.c', 'd2', duplicate ? '客厅灯' : '书房灯', '台灯', ['turn_on'], false, false),
        ])
          {
            'id': 'row-$id', 'entity_id': id, 'name': name, 'card': card,
            'device': device, 'area': '', 'view': view, 'control': control,
            'commands': commands,
          },
      ],
    });

void main() {
  test('查询按设备分组，编号绑定上次快照，只更新未满足的权限', () {
    final review = _review();
    expect(review.pending, hasLength(2));
    expect(review.listing, contains('1. 客厅灯'));
    expect(review.listing, isNot(contains('小灯')));
    final intent = HaGrantIntent.parse(
      '{"reply":"","action":null,"haPermissions":{"account":"previous","access":"control","targets":["1","2"]}}',
      '授权第1和2台并允许控制',
    )!;
    final plan = _review().select(intent, previous: review);
    expect(plan.toJson()['ids'], ['row-light.a', 'row-sensor.a', 'row-light.c']);
    expect(plan.description, contains('仅授权给 小明（alice@example.com）'));
    expect(plan.toJson()['user_id'], 'alice');
    expect(plan.toJson().containsKey('role'), isFalse);
    expect(() => _review(userId: 'bob').select(intent, previous: review), throwsStateError);
    expect(plan.description, contains('常规控制待补齐 → 查看与常规控制（开启、关闭）'));
    expect(plan.description, contains('未授权 → 仅查看'));
    expect(plan.toJson().containsKey('commands'), isFalse);
    expect(() => review.select(intent), throwsStateError);
    expect(() => _review(revision: 'b').select(intent, previous: review), throwsStateError);
  });

  test('整卡查看不会覆盖已有控制，单独点名只作用于该功能，歧义时整批取消', () {
    final review = _review();
    const view = HaGrantIntent('小明', 'view', ['客厅灯']);
    expect(review.select(view).toJson()['ids'], ['row-sensor.a']);
    const feature = HaGrantIntent('小明', 'control', ['主灯']);
    expect(review.select(feature).toJson()['ids'], ['row-light.a']);
    expect(() => _review(duplicate: true).select(view), throwsStateError);
    expect(() => review.select(const HaGrantIntent('小明', 'view', ['书房灯', '未找到'])),
        throwsStateError);
  });

  test('按昵称唯一匹配，重名需要完整邮箱，本人和前次查询仅解析为一个账号', () {
    final members = [
      for (final id in ['alice', 'bob'])
        NasFamilyMemberDto(id: id, nickname: '小明', email: '$id@example.com',
            role: 'member', joinedAt: DateTime.utc(2026)),
    ];
    String resolve(String name) =>
        HaGrantIntent(name, 'query', const []).resolve('self-id', members, _review());
    expect(() => resolve('小明'), throwsStateError);
    expect(resolve('BOB@example.com'), 'bob');
    expect(resolve('self'), 'self-id');
    expect(resolve('previous'), 'alice');
    expect(() => resolve('member'), throwsStateError);
  });

  test('同角色账号分别授权，个人拒绝覆盖角色允许', () {
    final entity = NasHaEntity.fromJson({
      'id': 'row', 'integration_id': 'ha', 'entity_id': 'light.room',
      'domain': 'light', 'name': '灯', 'is_visible': true, 'is_controllable': true,
      'capabilities': ['on_off'],
    });
    NasHaEntityPermission permission(String? userId, bool view) =>
        NasHaEntityPermission(integrationId: 'ha', entityId: 'light.room', role: 'member',
            userId: userId, canView: view, canControl: false, allowedCommands: const []);
    final grants = [permission('bob', true), permission(null, true), permission('alice', false)];
    NasHaEntityPermission? getFor(String id) =>
        NasHaEntityPermission.effective(grants, entity, 'member', id);
    expect(getFor('alice')?.canView, isFalse);
    expect(getFor('bob')?.userId, 'bob');
    expect(getFor('third')?.userId, isNull);
    expect(getFor('third')?.canView, isTrue);
    expect(NasHaEntityPermission.fromJson(getFor('alice')!.toJson()).userId, 'alice');
  });

  test('拒绝把账号、伪造设备、混合指令、错误编号和只读要求扩大成控制', () {
    String envelope({String account = '小明', String device = '主灯', Object? action}) => jsonEncode({
      'action': action,
      'haPermissions': {'account': account, 'access': 'control', 'targets': [device]},
    });
    const question = '给小明授权主灯并允许控制';
    expect(HaGrantIntent.parse(envelope(), question)!.targets, ['主灯']);
    expect(() => HaGrantIntent.parse(envelope(account: '其他人'), question), throwsFormatException);
    expect(() => HaGrantIntent.parse(envelope(), '只给一个成员账号授权主灯控制'), throwsFormatException);
    expect(() => HaGrantIntent.parse(envelope(account: 'previous'), question), throwsFormatException);
    expect(() => HaGrantIntent.parse(envelope(account: '普通成员'), '给普通成员授权主灯控制'), throwsFormatException);
    expect(() => HaGrantIntent.parse(envelope(device: '台灯'), question), throwsFormatException);
    expect(() => HaGrantIntent.parse(envelope(action: {'kind': 'device_control'}), question), throwsFormatException);
    expect(() => HaGrantIntent.parse(envelope(), '给小明授权查看主灯'), throwsFormatException);
    expect(() => HaGrantIntent.parse(envelope(device: '1'), '给小明授权第11台控制'), throwsFormatException);
  });
}
