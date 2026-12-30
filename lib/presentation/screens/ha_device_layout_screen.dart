import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models/nas_homeassistant_models.dart';
import '../controllers/providers.dart';
import '../widgets/momo_components.dart';

bool _manager(WidgetRef ref) {
  final account = ref.watch(nasAccountProvider);
  final role = account.family.current?.membership.role;
  return account.isAuthenticated && !account.isLoading && account.family.hasFamily &&
      (role == 'owner' || role == 'admin');
}

class HaDeviceLayoutScreen extends ConsumerStatefulWidget {
  const HaDeviceLayoutScreen({super.key});

  @override
  ConsumerState<HaDeviceLayoutScreen> createState() => _LayoutState();
}

class _LayoutState extends ConsumerState<HaDeviceLayoutScreen> {
  static const actions = {
    'group': '合并或改名',
    'split': '逐项拆分',
    'hide': '隐藏',
    'show': '取消隐藏',
    'reset': '恢复自动分组并显示',
    'publish': '发布到 Apple 家庭',
    'publish_batch': '按卡片批量发布',
    'unpublish': '取消 Apple 家庭发布',
  };
  final _selected = <NasHaEntity>{};
  String _query = '';
  String? _feedback;

  bool _editable(NasHaEntity item) =>
      (ref.read(smartHomeControllerProvider).fusion == null || item.revision.startsWith('fusion-')) &&
      !item.managementOnly && !{'scene', 'script'}.contains(item.domain);

  Future<void> _review(String action, List<NasHaEntity> selection) async {
    final batch = action == 'publish_batch';
    final publish = action == 'publish' || batch;
    final apple = publish || action == 'unpublish';
    bool supported(NasHaEntity item) => const {'switch', 'light', 'climate'}.contains(item.domain) ||
        item.domain == 'sensor' &&
            const {'power', 'energy', 'temperature', 'humidity'}.contains(item.deviceClass);
    final existing = {
      for (final item in ref.read(smartHomeControllerProvider).entityCatalog)
        if (item.published) item.cardKey,
    };
    final items = batch
        ? selection.where((item) => supported(item) && !item.hidden &&
            !existing.contains(item.cardKey)).toList()
        : selection;
    if (items.isEmpty) {
      setState(() => _feedback = '所选设备中没有待发布的功能。');
      return;
    }
    final omitted = batch ? selection.where((item) => !items.contains(item)).toList() : const <NasHaEntity>[];
    final shared = items.first.revision.startsWith('fusion-');
    final needsPower = publish && !batch && items.any((e) => e.deviceClass == 'power');
    final selectedPerCard = <String, int>{};
    for (final item in items) {
      selectedPerCard.update(item.cardKey, (count) => count + 1, ifAbsent: () => 1);
    }
    final fusion = ref.read(smartHomeControllerProvider).fusion;
    if (publish && fusion?.blocked == true) {
      setState(() => _feedback = '桥接已暂停，请先在 HA 核对来源、重复发布和存储状态。');
      return;
    }
    if (action == 'publish' && fusion?.canPublish(items, batch: false) != true) {
      setState(() => _feedback = '单件发布请选择同一张未发布卡片的可见功能。多张卡片可按卡片批量发布。');
      return;
    }
    var idleText = '', activeText = '';
    var approved = false;
    var exclusive = false;
    final tooMany = batch
        ? selectedPerCard.values.any((count) => count > 11)
        : items.length > 11;
    if (apple && (!shared || tooMany || items.any((item) =>
        !item.revision.startsWith('fusion-') || item.published == publish || !supported(item)))) {
      setState(() => _feedback = batch
          ? '请选择可发布的未隐藏功能，每张卡片最多 11 项，已发布卡片请单独调整。'
          : publish
          ? '请选择同一配件支持的未发布功能，最多 11 项。'
          : '请选择同一配件的所有已发布功能。');
      return;
    }
    final named = action == 'publish' || action == 'group';
    final maxLength = shared ? 48 : 64;
    var name = items.first.cardName;
    String destination(NasHaEntity item) => switch (action) {
      'group' || 'publish' => name,
      'publish_batch' => item.cardName,
      'split' => item.name,
      'reset' => item.deviceName ?? item.name,
      _ => actions[action]!,
    };
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => Consumer(builder: (context, ref, _) {
        final current = ref.watch(smartHomeControllerProvider).entityCatalog;
        if (!_manager(ref) || !selection.every(current.contains)) {
          return const AlertDialog(content: Text('身份或目录已变化，请返回重新选择。'));
        }
        return StatefulBuilder(builder: (context, update) => AlertDialog(
          title: Text(actions[action]!),
          content: SingleChildScrollView(child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (named) TextFormField(
                initialValue: name,
                maxLength: maxLength,
                decoration: const InputDecoration(labelText: '设备显示名'),
                onChanged: (value) => update(() => name = value.trim()),
              ),
              for (final item in items)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Text('${item.cardName} · ${item.entityId}\n→ ${destination(item)}'),
                ),
              if (apple) ...[
                const Divider(),
                if (batch)
                  Text('将选中的 ${selectedPerCard.length} 张设备卡片分别发布，保留原分组、名称和户型点位。插座发布为开关。'),
                if (omitted.isNotEmpty)
                  Text('保留现状：${omitted.map((item) => item.name).join('、')}'),
                if (needsPower) ...[
                  const Text('留空则仅发布开关。功率和电量仍在 MomoBox 显示。'),
                  TextField(key: const ValueKey('fusion-idle'), decoration: const InputDecoration(labelText: '实测空载上限（W）'),
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    onChanged: (v) => update(() => idleText = v.trim())),
                  TextField(key: const ValueKey('fusion-active'), decoration: const InputDecoration(labelText: '实测工作下限（W）'),
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    onChanged: (v) => update(() => activeText = v.trim())),
                ],
                CheckboxListTile(contentPadding: EdgeInsets.zero, value: approved,
                  title: Text(publish ? '允许 Apple 家庭成员使用所选功能，权限独立于 MomoBox'
                      : '确认移除此配件，相关场景和自动化可能失效'),
                  onChanged: (value) => update(() => approved = value == true)),
                CheckboxListTile(contentPadding: EdgeInsets.zero, value: exclusive,
                  title: Text(publish ? '已核实设备归属、其他桥和直连配件，无重复发布'
                      : '已核实整组功能，至少保留一个已发布配件'),
                  onChanged: (value) => update(() => exclusive = value == true)),
              ] else
                Text(shared ? '保存到 HA 的 Fusion，保留逐项授权。' : '仅调整家庭展示，保留逐项授权。'),
            ],
          )),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
            FilledButton(
              onPressed: (named && (name.trim().isEmpty || name.runes.length > maxLength))
                  || (apple && (!approved || !exclusive)) ||
                  (needsPower && !_validOutletThresholds(idleText, activeText))
                  ? null : () => Navigator.pop(context, true),
              child: const Text('保存'),
            ),
          ],
        ));
      }),
    );
    if (confirmed != true || !mounted) return;
    try {
      await ref.read(smartHomeControllerProvider.notifier)
          .changeLayout(action, items, named ? name : '',
              idle: double.tryParse(idleText), active: double.tryParse(activeText),
              approved: approved, exclusive: exclusive);
      if (mounted) {
        setState(() {
          _selected.clear();
          _feedback = apple ? '已更新 Apple 家庭发布范围。' : '已保存设备组合。';
        });
      }
    } catch (_) {
      if (mounted) setState(() => _feedback = apple ? '无法确认发布结果，请刷新并核对权限、原生桥、来源及剩余配件。' : '请刷新目录。已发布配件需整组改名，拆分前先取消发布。');
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_manager(ref)) {
      return Scaffold(appBar: AppBar(), body: const Center(child: Text('需要家庭管理员权限。')));
    }
    final state = ref.watch(smartHomeControllerProvider);
    final fusion = state.fusion;
    final groups = <String, List<NasHaEntity>>{};
    for (final entity in state.entityCatalog) {
      groups.putIfAbsent(entity.cardKey, () => []).add(entity);
    }
    final selected = state.entityCatalog.where(_selected.contains).toList();
    final busy = state.isLoading || state.isCommandLoading;
    final visible = groups.values.where((group) => group.any((e) =>
        [e.cardName, e.name, e.areaName, e.entityId].join(' ').toLowerCase().contains(_query))).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('设备组合与发布'), actions: [
        IconButton(
          tooltip: '刷新目录',
          onPressed: busy ? null : () {
            setState(() {
              _selected.clear();
              _feedback = null;
            });
            ref.read(smartHomeControllerProvider.notifier).refresh();
          },
          icon: const Icon(Icons.refresh),
        ),
      ]),
      body: SafeArea(child: Column(children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: TextField(
            decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: '设备、房间或实体'),
            onChanged: (q) => setState(() => _query = q.trim().toLowerCase()),
          ),
        ),
        if (fusion != null) ListTile(
          leading: const Icon(Icons.hub_outlined),
          title: const Text('HomeKit Fusion'),
          subtitle: Text(fusion.blocked ? '桥接暂停，请检查 HA 来源和原生桥'
              : fusion.paired ? 'Apple 家庭已配对' : 'Apple 家庭未配对'),
        ),
        if (busy) const LinearProgressIndicator(),
        if (state.catalogError != null || _feedback != null)
          Text(state.catalogError ?? _feedback!),
        if (!busy && visible.isEmpty) const Text('没有匹配的设备，请在 HA 设置中核对目录。'),
        Expanded(child: ListView.builder(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          itemCount: visible.length,
          itemBuilder: (context, index) {
            final group = visible[index];
            final editable = group.where(_editable).toList();
            final all = editable.every(_selected.contains);
            return MomoCard(child: Column(children: [
              CheckboxListTile(
                title: Text(group.first.cardName),
                subtitle: Text(group.map((e) => e.areaName ?? '未分区').toSet().join(' · ')),
                value: editable.isNotEmpty && all,
                onChanged: busy || editable.isEmpty ? null : (_) => setState(() {
                  if (all) {
                    _selected.removeAll(editable);
                  } else {
                    _selected.addAll(editable);
                  }
                }),
              ),
              for (final item in group) CheckboxListTile(
                key: ValueKey('ha-layout-${item.id}'),
                title: Text(item.name),
                subtitle: Text([item.entityId, if (item.hidden) '已隐藏',
                  if (item.published)
                    const {'power', 'energy'}.contains(item.deviceClass)
                        ? '配件关联读数' : 'Apple 家庭已发布',
                  if (!_editable(item)) '不参与组合'].join(' · ')),
                value: _selected.contains(item),
                onChanged: busy || !_editable(item) ? null : (yes) => setState(() {
                  if (yes == true) {
                    _selected.add(item);
                  } else {
                    _selected.remove(item);
                  }
                }),
              ),
            ]));
          },
        )),
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(children: [
            TextButton(
              onPressed: selected.isEmpty ? null : () => setState(_selected.clear),
              child: Text('清空（${selected.length}）'),
            ),
            const Spacer(),
            PopupMenuButton<String>(
              enabled: !busy && selected.isNotEmpty && selected.length <= 150,
              onSelected: (value) => _review(value, selected),
              itemBuilder: (_) => [
                for (final action in actions.entries)
                  if (!{'publish', 'publish_batch', 'unpublish'}.contains(action.key) || fusion != null)
                  PopupMenuItem(value: action.key, child: Text(action.value)),
              ],
              child: const Padding(padding: EdgeInsets.all(12), child: Text('预览操作 ▾')),
            ),
          ]),
        ),
      ])),
    );
  }
}

bool _validOutletThresholds(String idleText, String activeText) {
  if (idleText.isEmpty && activeText.isEmpty) return true;
  final idle = double.tryParse(idleText);
  final active = double.tryParse(activeText);
  return idle != null && active != null && idle.isFinite && active.isFinite &&
      idle >= 0 && active > idle;
}
