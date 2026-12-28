import 'dart:convert';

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
    'draft': '生成 Fusion 草稿',
  };
  final _selected = <NasHaEntity>{};
  String _query = '';
  String? _feedback;

  bool _editable(NasHaEntity item) =>
      !item.managementOnly && !{'scene', 'script'}.contains(item.domain);

  Future<void> _review(String action, List<NasHaEntity> items) async {
    final draft = action == 'draft';
    if (draft && (items.length > 11 || items.any((item) => item.bindingProof == null ||
        !{'switch', 'sensor', 'light', 'climate'}.contains(item.domain)))) {
      setState(() => _feedback = '请选择最多 11 个已登记的开关、传感器、灯或空调。');
      return;
    }
    final named = draft || action == 'group';
    var name = items.first.cardName;
    String destination(NasHaEntity item) => switch (action) {
      'group' || 'draft' => name,
      'split' => item.name,
      'reset' => item.deviceName ?? item.name,
      _ => actions[action]!,
    };
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => Consumer(builder: (context, ref, _) {
        final current = ref.watch(smartHomeControllerProvider).entityCatalog;
        if (!_manager(ref) || !items.every(current.contains)) {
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
                maxLength: draft ? 48 : 64,
                decoration: const InputDecoration(labelText: '设备显示名'),
                onChanged: (value) => update(() => name = value.trim()),
              ),
              for (final item in items)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Text('${item.cardName} · ${item.entityId}\n→ ${destination(item)}'),
                ),
              if (draft) ...[
                const Divider(),
                const Text('复制到 HA 的 HomeKit Fusion 配置中审核。草稿含实体名称和地址，不会自动发布。'),
                SelectableText(jsonEncode({
                  'version': 1,
                  'name': name,
                  'entities': {for (final item in items) item.entityId: item.bindingProof},
                })),
              ] else
                const Text('仅调整家庭展示，保留逐项授权。'),
            ],
          )),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: Text(draft ? '关闭' : '取消')),
            if (!draft) FilledButton(
              onPressed: named && (name.isEmpty || name.runes.length > 64)
                  ? null : () => Navigator.pop(context, true),
              child: const Text('保存'),
            ),
          ],
        ));
      }),
    );
    if (confirmed != true || !mounted || draft) return;
    try {
      await ref.read(smartHomeControllerProvider.notifier)
          .changeLayout(action, items, named ? name : '');
      if (mounted) {
        setState(() {
          _selected.clear();
          _feedback = '已保存设备组合。';
        });
      }
    } catch (_) {
      if (mounted) setState(() => _feedback = '未能确认保存结果，请刷新目录并检查权限和选择。');
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_manager(ref)) {
      return Scaffold(appBar: AppBar(), body: const Center(child: Text('需要家庭管理员权限。')));
    }
    final state = ref.watch(smartHomeControllerProvider);
    final groups = <String, List<NasHaEntity>>{};
    for (final entity in state.entityCatalog) {
      groups.putIfAbsent(entity.cardKey, () => []).add(entity);
    }
    final selected = state.entityCatalog.where(_selected.contains).toList();
    final busy = state.isLoading || state.isCommandLoading;
    final visible = groups.values.where((group) => group.any((e) =>
        [e.cardName, e.name, e.areaName, e.entityId].join(' ').toLowerCase().contains(_query))).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('设备组合'), actions: [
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
        if (busy) const LinearProgressIndicator(),
        if (state.catalogError != null || _feedback != null)
          Text(state.catalogError ?? _feedback!),
        if (!busy && visible.isEmpty) const Text('没有匹配的设备，请先在 HA 设置中发现实体。'),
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
