import 'dart:convert';

import 'nas_family_device_models.dart';

/// Resolve names locally. Only a NAS family member ID may reach the grant API.
class HaGrantIntent {
  const HaGrantIntent(this.account, this.access, this.targets);

  final String account;
  final String access;
  final List<String> targets;

  static HaGrantIntent? parse(String answer, String question) {
    Object? value;
    try {
      value = jsonDecode(answer);
    } on FormatException {
      return null;
    }
    if (value is! Map || !value.containsKey('haPermissions')) return null;
    const invalid = FormatException('请指定一个家庭账号和要授权的设备，可使用昵称、邮箱和刚查到的设备编号。');
    final data = value['haPermissions'];
    if (value['action'] != null ||
        value.keys.any((key) => !const {'reply', 'action', 'haPermissions'}.contains(key)) ||
        data is! Map || data.length != 3) {
      throw invalid;
    }
    final account = data['account'];
    final access = data['access'];
    final targets = data['targets'];
    if (account is! String || account.trim().isEmpty || account.trim() != account ||
        account.length > 320 ||
        access is! String || !const {'query', 'view', 'control'}.contains(access) ||
        targets is! List || targets.length > 150 ||
        (access == 'query') != targets.isEmpty ||
        RegExp(r'普通成员|全体成员|所有成员|所有账号|所有账户|所有人|管理员|创建者|全家').hasMatch(question)) {
      throw invalid;
    }
    if (account != 'self' && account != 'previous' &&
        !question.toLowerCase().contains(account.toLowerCase())) {
      throw invalid;
    }
    if (access != 'query') {
      final compact = question.replaceAll(RegExp(r'\s+'), '');
      final instruction = question.replaceAll(RegExp(r'尚?未授权|没有授权|没授权'), '');
      if (RegExp(r'撤销|取消|禁止|不要|不允许|关闭权限|拒绝|不授权|不控制|不能|不想|别给|不要给|不予|不给|不开放|不需要').hasMatch(question) ||
          !RegExp(r'授权|允许|开放|开通|赋予|授予|可控').hasMatch(instruction) ||
          (access == 'control' && (!RegExp(r'控制|可控|操控|操作').hasMatch(question) ||
              RegExp(r'仅查看|只查看|只读|只允许查看|仅允许查看|不.*控').hasMatch(question))) ||
          (account == 'self' && !question.contains('我')) ||
          (account == 'previous' && RegExp(r'给(?!第|刚才|上面|这些|它|这|[0-9])|账号|账户|@|我').hasMatch(compact))) {
        throw invalid;
      }
      final selection = account == 'previous' || account == 'self'
          ? question.toLowerCase() : question.toLowerCase().replaceFirst(account.toLowerCase(), '');
      final numbers = RegExp(r'[0-9]+').allMatches(selection).map((m) => m[0]).toSet();
      for (final target in targets) {
        if (target is! String || target.trim().isEmpty || target != target.trim() ||
            target.length > 255 || !selection.contains(target.toLowerCase()) ||
            (int.tryParse(target) != null && !numbers.contains(target)) ||
            const {'所有', '全部', '都', '所有设备', '全部设备', '*'}.contains(target)) {
          throw invalid;
        }
      }
    }
    return HaGrantIntent(account, access, List<String>.unmodifiable(targets.cast<String>()));
  }

  String resolve(String? self, List<NasFamilyMemberDto> members, HaGrantReview? previous) {
    if (account == 'self' && self != null && self.isNotEmpty) return self;
    if (account == 'previous') {
      if (previous == null) throw StateError('请先查询该账号的未授权设备。');
      return previous.userId;
    }
    final matches = members.where((member) =>
        member.nickname.toLowerCase() == account.toLowerCase() ||
        member.email.toLowerCase() == account.toLowerCase()).toList();
    if (account == 'self' || matches.length != 1 || matches.single.id.isEmpty) {
      throw StateError('未找到唯一的家庭账号，请核对成员名单或用完整邮箱指定一个账号。');
    }
    return matches.single.id;
  }
}

class HaGrantFeature {
  HaGrantFeature.fromJson(Map<String, dynamic> data)
      : id = data['id'] as String,
        entityId = data['entity_id'] as String,
        name = data['name'] as String,
        device = data['device'] as String,
        card = data['card'] as String,
        area = data['area'] as String,
        view = data['view'] as bool,
        control = data['control'] as bool,
        commands = List<String>.unmodifiable((data['commands'] as List).cast<String>()) {
    if ([id, entityId, card, name, device].any((s) => s.trim().isEmpty)) {
      throw const FormatException('设备信息不完整。');
    }
  }

  final String id, entityId, name, device, card, area;
  final bool view, control;
  final List<String> commands;

  bool needs(String access) => !control && (!view || (access == 'control' && commands.isNotEmpty));
  String get status => !view ? '未授权' : control ? '常规控制已授权'
      : commands.isEmpty ? '查看已授权' : '常规控制待补齐';
}

class HaGrantReview {
  HaGrantReview.fromJson(this.integrationId, this.userId, Map<String, dynamic> json)
      : nickname = json['target']['nickname'] as String,
        email = json['target']['email'] as String,
        revision = json['revision'] as String,
        features = List.unmodifiable([
          for (final item in (json['features'] as List? ?? const []))
            HaGrantFeature.fromJson(item as Map<String, dynamic>),
        ]) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(revision) ||
        features.map((f) => f.id).toSet().length != features.length ||
        userId.isEmpty || json['target']['user_id'] != userId ||
        nickname.trim().isEmpty || email.trim().isEmpty ||
        !const {'owner', 'admin', 'member'}.contains(json['target']['role'])) {
      throw const FormatException('设备授权预览无效。');
    }
  }

  final String integrationId, userId, nickname, email, revision;
  String get label => '$nickname（$email）';
  final List<HaGrantFeature> features;

  late final Map<String, List<HaGrantFeature>> cards = _group();
  Map<String, List<HaGrantFeature>> _group() {
    final result = <String, List<HaGrantFeature>>{};
    for (final f in features) {
      result.putIfAbsent(f.card, () => []).add(f);
    }
    return result;
  }

  late final pending = cards.values.where((card) => card.any((f) => f.needs('control'))).toList();
  String get summary {
    if (features.isEmpty) return '当前连接没有可授权的日常设备，请先在 HA 设置中核对目录。';
    if (pending.isEmpty) return '该账号没有待授权的日常设备。';
    return '该账号有 ${pending.length} 台设备尚未完全授权。可按名称或编号指定要授权的设备。';
  }

  String get listing => [
    label,
    for (final (i, card) in pending.indexed)
      [
        '${i + 1}. ${card.first.device}',
        ...card.map((f) => f.area).where((s) => s.isNotEmpty).toSet(),
        for (final f in card.where((f) => f.needs('control')))
          '${f.name}（${f.status}${f.commands.isEmpty ? "，可授予查看" : ""}）',
      ].join(' · '),
  ].join('\n\n');

  HaGrantPlan select(HaGrantIntent intent, {HaGrantReview? previous}) {
    if (!const {'view', 'control'}.contains(intent.access) || intent.targets.isEmpty) {
      throw StateError('请明确指定要授权的设备。');
    }
    if (intent.account == 'previous' &&
        (previous == null || previous.userId != userId ||
         previous.integrationId != integrationId || previous.revision != revision)) {
      throw StateError('上次查询的账号、设备或权限已变化，请重新查询。');
    }
    final selected = <String, HaGrantFeature>{};
    for (final target in intent.targets) {
      final number = int.tryParse(target);
      final List<HaGrantFeature> matches;
      if (number != null) {
        if (previous == null || previous.integrationId != integrationId ||
            previous.userId != userId || previous.revision != revision ||
            number < 1 || number > previous.pending.length) {
          throw StateError('编号已失效或不在列表内，请重新查询未授权设备。');
        }
        matches = cards[previous.pending[number - 1].first.card]!;
      } else {
        final byName = cards.values.where((c) => c.first.device == target).toList();
        final exact = features.where((f) => f.name == target || f.entityId == target).toList();
        if (byName.length == 1 && exact.every((f) => f.card == byName.single.first.card)) {
          matches = byName.single;
        } else if (byName.isEmpty && exact.length == 1) {
          matches = exact;
        } else {
          throw StateError('设备名称不唯一或未找到，请查询后用编号指定。');
        }
      }
      for (final f in matches.where((f) => f.needs(intent.access))) {
        selected[f.id] = f;
      }
    }
    if (selected.isEmpty) throw StateError('所选功能已授权或不支持该权限，无需更改。');
    if (selected.length > 150) throw StateError('一次最多授权 150 项功能，请分批指定。');
    return HaGrantPlan._(this, intent.access, List.unmodifiable(selected.values));
  }
}

class HaGrantPlan {
  const HaGrantPlan._(this.review, this.access, this.changes);
  final HaGrantReview review;
  final String access;
  final List<HaGrantFeature> changes;

  static const _labels = {
    'turn_on': '开启', 'turn_off': '关闭', 'toggle': '切换',
    'set_brightness': '亮度', 'set_temperature': '温度',
    'set_hvac_mode': '空调模式', 'play': '播放', 'pause': '暂停',
  };

  String get description => [
    '仅授权给 ${review.label}，共 ${changes.length} 项功能。',
    for (final f in changes)
      '${f.device} · ${f.name}（${f.entityId}）\n${f.status} → '
      '${access == "control" && f.commands.isNotEmpty ? "查看与常规控制（${f.commands.map((c) => _labels[c] ?? c).join("、")}）" : "仅查看"}',
  ].join('\n\n');

  Map<String, dynamic> toJson() => {
    'operation': 'apply', 'integration_id': review.integrationId,
    'user_id': review.userId, 'revision': review.revision,
    'access': access, 'ids': [for (final f in changes) f.id],
  };
}
