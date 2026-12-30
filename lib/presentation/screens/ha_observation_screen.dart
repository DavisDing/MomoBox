import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../application/ai_fallback_executor.dart';
import '../../application/household_ai_service.dart';
import '../../domain/inventory/calendar_date.dart';
import '../controllers/providers.dart';
import '../widgets/household_ai_fields.dart';

class HaObservationScreen extends ConsumerStatefulWidget {
  const HaObservationScreen(this.service, {super.key});
  final HouseholdAiService service;

  @override
  ConsumerState<HaObservationScreen> createState() =>
      _HaObservationScreenState();
}

class _HaObservationScreenState extends ConsumerState<HaObservationScreen> {
  late Future<HouseholdRow> _report = widget.service.observations(null);
  String? _date;
  String? _answer;
  bool _busy = false;
  final _maintenanceIds = <(String, String), String>{};

  void _reload() => setState(() {
    _answer = null;
    _report = widget.service.observations(_date);
  });

  Future<void> _changeDay(HouseholdRow report, int days) async {
    final date = CalendarDate.decode(report['date'] as String);
    _date = CalendarDate.encode(date.add(Duration(days: days)));
    _reload();
  }

  String _localTime(HouseholdRow report, Object? raw) {
    final instant = DateTime.tryParse(raw is String ? raw : '');
    final zone = report['time_zone'];
    if (instant == null || zone is! String) return '';
    CalendarDate.validateTimeZone(zone);
    final local = tz.TZDateTime.from(instant, tz.getLocation(zone));
    return '${CalendarDate.encode(local)} '
        '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
  }

  String _eventName(Object? kind) => switch (kind) {
    'door' => '开门',
    'activity' => '传感器触发',
    'cycle' => '运行完成',
    'maintenance' => '保养完成',
    _ => '事件',
  };

  Future<void> _summarize(
    HouseholdRow report,
    List<HouseholdRow> groups,
  ) async {
    final recent = groups.take(60).toList();
    setState(() => _busy = true);
    try {
      final confirmed = await confirmHousehold(
        context,
        title: '生成家居事件摘要',
        body:
            '将把 ${report['date']} 的最近 ${recent.length} 组事件发送给 NAS 配置的 AI（可能使用备用服务），包括实体名称、事件次数和首末时间。',
        action: '发送并总结',
      );
      if (!confirmed || !mounted) return;
      final reply = await widget.service.answer(
        task:
            '按家庭日期概括记录中的开门、传感器活动和设备运行。合并同类事件，'
            '保留准确次数和首末时间。不推断人员身份、安全状态、漏记期间或未观察到的活动。',
        question: '概括 ${report['date']} 的家居事件（家庭时区 ${report['time_zone']}）。',
        sources: [
          for (final group in recent)
            {
              '设备': rowText(group, 'name', limit: 140),
              '事件': _eventName(group['kind']),
              '次数': group['count'],
              '首次': _localTime(report, group['first_at']),
              '末次': _localTime(report, group['last_at']),
            },
        ],
      );
      if (mounted) {
        setState(() => _answer = reply.isEmpty ? 'AI 未返回可用摘要。' : reply);
      }
    } catch (error) {
      if (mounted) householdNotice(context, aiFailureMessage(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _configure(List<HouseholdRow> rules) async {
    setState(() => _busy = true);
    try {
      final entities = await widget.service.entities();
      if (!mounted) return;
      if (entities.isEmpty) {
        householdNotice(context, '请在 HA 设置中核对目录，并为相关设备开启查看权限。');
        return;
      }
      final saved = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (_) => _ObservationEditor(widget.service, entities, rules),
        ),
      );
      if (saved == true && mounted) _reload();
    } catch (_) {
      if (mounted) householdNotice(context, '无法读取 HA 实体，请检查 NAS 和 HA 设置。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _maintained(HouseholdRow rule) async {
    setState(() => _busy = true);
    final key = (rule['integration_id'] as String, rule['entity_id'] as String);
    try {
      final confirmed = await confirmHousehold(
        context,
        title: '记录本次保养',
        body: '将确认「${rule['name']}」刚完成保养，并从这次重新计算运行次数和保养周期。',
        action: '确认完成',
      );
      if (!confirmed || !mounted) return;
      final id = _maintenanceIds.putIfAbsent(key, HouseholdAiService.requestId);
      await widget.service.completeMaintenance({
        'id': id,
        'integration_id': key.$1,
        'entity_id': key.$2,
      });
      _maintenanceIds.remove(key);
      if (mounted) _reload();
    } catch (_) {
      if (mounted) householdNotice(context, '保养记录保存结果未确认，可重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final role = ref.watch(nasFamilyStateProvider).current?.membership.role;
    final canManage = role == 'owner' || role == 'admin';
    return Scaffold(
      appBar: AppBar(title: const Text('家居事件与保养')),
      body: FutureBuilder(
        future: _report,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          final report = snapshot.data;
          if (report == null) {
            return Center(
              child: TextButton(
                onPressed: _reload,
                child: const Text('家居记录读取失败，重试'),
              ),
            );
          }
          final groups = HouseholdAiService.rows(report, 'events');
          final rules = HouseholdAiService.rows(report, 'maintenance');
          final maintenance = rules.where((rule) => rule['kind'] == 'cycle');
          final today = CalendarDate.encode(
            CalendarDate.today(timeZone: report['time_zone'] as String),
          );
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (_busy) const LinearProgressIndicator(),
              Text('保养提醒', style: Theme.of(context).textTheme.titleMedium),
              if (maintenance.isEmpty)
                const ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('暂无设备保养规则。'),
                ),
              for (final rule in maintenance)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    rule['due'] == true
                        ? Icons.notifications_active_outlined
                        : Icons.build_outlined,
                  ),
                  title: Text(
                    '${rule['name']} · ${rule['due'] == true ? '已到保养周期' : '保养周期内'}',
                  ),
                  subtitle: Text(
                    [
                      '已运行 ${rule['cycles']} 次'
                          '${(rule['cycle_limit'] as int) > 0 ? ' / ${rule['cycle_limit']} 次' : ''}',
                      if ((rule['day_limit'] as int) > 0)
                        '每 ${rule['day_limit']} 天保养',
                      '起算 ${_localTime(report, rule['since'])}',
                    ].join('\n'),
                  ),
                  onTap: !canManage || _busy ? null : () => _maintained(rule),
                  trailing:
                      canManage
                          ? const Icon(
                            Icons.check_circle_outline,
                            semanticLabel: '记录完成保养',
                          )
                          : null,
                ),
              if (canManage)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: _busy ? null : () => _configure(rules),
                    icon: const Icon(Icons.tune),
                    label: const Text('管理监测规则'),
                  ),
                ),
              const Divider(),
              Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  IconButton(
                    onPressed: _busy ? null : () => _changeDay(report, -1),
                    tooltip: '前一天',
                    icon: const Icon(Icons.chevron_left),
                  ),
                  Text(report['date'] as String),
                  IconButton(
                    onPressed:
                        _busy || report['date'] == today
                            ? null
                            : () => _changeDay(report, 1),
                    tooltip: '后一天',
                    icon: const Icon(Icons.chevron_right),
                  ),
                  IconButton(
                    onPressed: _busy ? null : _reload,
                    tooltip: '刷新',
                    icon: const Icon(Icons.refresh),
                  ),
                  FilledButton(
                    onPressed:
                        _busy || groups.isEmpty
                            ? null
                            : () => _summarize(report, groups),
                    child: const Text('AI 摘要'),
                  ),
                ],
              ),
              if (_answer != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: SelectableText(_answer!),
                ),
              if (groups.isEmpty)
                const ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('这一天没有可查看的事件记录。'),
                ),
              for (final group in groups)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    '${group['name']} · ${_eventName(group['kind'])} ${group['count']} 次',
                  ),
                  subtitle: Text(
                    [
                      _localTime(report, group['first_at']),
                      if (group['last_at'] != group['first_at'])
                        _localTime(report, group['last_at']),
                    ].join(' – '),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _ObservationEditor extends StatefulWidget {
  const _ObservationEditor(this.service, this.entities, this.rules);
  final HouseholdAiService service;
  final List<HouseholdRow> entities;
  final List<HouseholdRow> rules;

  @override
  State<_ObservationEditor> createState() => _ObservationEditorState();
}

class _ObservationEditorState extends State<_ObservationEditor> {
  final _filter = TextEditingController();
  final _start = TextEditingController();
  final _end = TextEditingController();
  final _cycles = TextEditingController();
  final _days = TextEditingController();
  HouseholdRow? _entity;
  String _kind = 'cycle';
  bool _busy = false;

  @override
  void dispose() {
    for (final field in [_filter, _start, _end, _cycles, _days]) {
      field.dispose();
    }
    super.dispose();
  }

  HouseholdRow? _rule(HouseholdRow entity) =>
      widget.rules
          .where(
            (rule) =>
                rule['integration_id'] == entity['integration_id'] &&
                rule['entity_id'] == entity['entity_id'],
          )
          .firstOrNull;

  void _select(HouseholdRow entity) {
    final rule = _rule(entity);
    setState(() {
      _entity = entity;
      _kind =
          rule?['kind'] as String? ??
          (entity['domain'] == 'binary_sensor' ? 'activity' : 'cycle');
      _start.text = rule?['start_state'] as String? ?? 'running';
      _end.text = rule?['end_state'] as String? ?? 'completed';
      _cycles.text = (rule?['cycle_limit'] ?? 0).toString();
      _days.text = (rule?['day_limit'] ?? 0).toString();
    });
  }

  Future<void> _save({bool disable = false}) async {
    final entity = _entity!;
    final cycles = int.tryParse(_cycles.text.trim());
    final days = int.tryParse(_days.text.trim());
    final start = _start.text.trim();
    final end = _end.text.trim();
    if (!disable &&
        _kind == 'cycle' &&
        (cycles == null ||
            cycles < 0 ||
            cycles > 100000 ||
            days == null ||
            days < 0 ||
            days > 3660 ||
            cycles + days == 0 ||
            start.isEmpty ||
            end.isEmpty ||
            start == end)) {
      householdNotice(context, '请选择不同的起始和完成状态，并至少填一个大于 0 的保养阈值。');
      return;
    }
    setState(() => _busy = true);
    try {
      final confirmed = await confirmHousehold(
        context,
        title: disable ? '停用监测规则' : '保存监测规则',
        body:
            disable
                ? '停止按这条规则收集「${entity['name']}」的新事件。已记录的事件可继续查看。'
                : 'NAS 会记录「${entity['name']}」符合该规则的事件，供家庭成员按 HA 查看权限访问。',
        action: disable ? '停用' : '保存',
      );
      if (!confirmed || !mounted) return;
      await widget.service.saveObservation({
        'integration_id': entity['integration_id'],
        'entity_id': entity['entity_id'],
        'kind': disable ? 'disabled' : _kind,
        'start_state': start,
        'end_state': end,
        'cycle_limit': cycles ?? 0,
        'day_limit': days ?? 0,
      });
      if (mounted) Navigator.pop(context, true);
    } catch (_) {
      if (mounted) householdNotice(context, '保存失败，请检查实体权限和状态值。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final entity = _entity;
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(title: const Text('监测规则')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (_busy) const LinearProgressIndicator(),
            if (entity == null) ...[
              TextField(
                controller: _filter,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(hintText: '搜索实体名称或 ID'),
              ),
              for (final option in widget.entities.where(
                (row) => '${row['name']} ${row['entity_id']}'
                    .toLowerCase()
                    .contains(_filter.text.trim().toLowerCase()),
              ))
                ListTile(
                  title: Text(option['name'] as String),
                  subtitle: Text(option['entity_id'] as String),
                  trailing:
                      _rule(option) == null
                          ? null
                          : const Icon(Icons.visibility_outlined),
                  onTap: () => _select(option),
                ),
            ] else ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(entity['name'] as String),
                subtitle: Text(entity['entity_id'] as String),
                trailing: TextButton(
                  onPressed:
                      _busy ? null : () => setState(() => _entity = null),
                  child: const Text('更换实体'),
                ),
              ),
              DropdownButtonFormField<String>(
                initialValue: _kind,
                decoration: const InputDecoration(labelText: '规则类型'),
                items: [
                  if (entity['domain'] == 'binary_sensor')
                    const DropdownMenuItem(
                      value: 'activity',
                      child: Text('记录传感器触发'),
                    ),
                  const DropdownMenuItem(
                    value: 'cycle',
                    child: Text('运行计次与保养'),
                  ),
                ],
                onChanged:
                    _busy
                        ? null
                        : (value) => setState(() {
                          _kind = value!;
                          if (_kind == 'cycle' &&
                              _start.text == 'off' &&
                              _end.text == 'on') {
                            _start.text = 'running';
                            _end.text = 'completed';
                          }
                        }),
              ),
              if (_kind == 'cycle') ...[
                const SizedBox(height: 12),
                householdField(_start, 'HA 运行状态值', maxLength: 100),
                householdField(_end, 'HA 完成状态值', maxLength: 100),
                householdField(
                  _cycles,
                  '运行多少次提醒（0 关闭）',
                  maxLength: 6,
                  keyboardType: TextInputType.number,
                ),
                householdField(
                  _days,
                  '间隔多少天提醒（0 关闭）',
                  maxLength: 4,
                  keyboardType: TextInputType.number,
                ),
              ],
              FilledButton(
                onPressed: _busy ? null : () => _save(),
                child: const Text('确认保存'),
              ),
              if (_rule(entity) != null)
                TextButton(
                  onPressed: _busy ? null : () => _save(disable: true),
                  child: const Text('停用规则'),
                ),
            ],
          ],
        ),
      ),
    );
  }
}
