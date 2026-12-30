import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/nas/nas_api_error.dart';
import '../../domain/models/inventory_models.dart';
import '../../domain/models/nas_homeassistant_models.dart';
import '../controllers/providers.dart';
import '../widgets/momo_components.dart';

final _configurationProvider = FutureProvider.autoDispose((ref) async {
  final repository = ref.watch(nasSmartHomeRepositoryProvider);
  final (groups, recipes, rules, integrations) =
      await (
        repository.listConsumableGroups(),
        repository.listConsumableRecipes(),
        repository.listLinkageRules(),
        repository.listIntegrations(),
      ).wait;
  final catalogs = await Future.wait(
    integrations.map(
      (integration) => repository.listEntityCatalog(integration.id),
    ),
  );
  return (
    groups: groups,
    recipes: recipes,
    rules: rules,
    entities: [for (final catalog in catalogs) ...catalog],
  );
});

class HaLinkageSettingsScreen extends ConsumerWidget {
  const HaLinkageSettingsScreen({super.key});

  Future<void> _edit(
    BuildContext context,
    WidgetRef ref, {
    required String title,
    required Widget fields,
    required Future<void> Function(String name) save,
    String? initialName,
  }) async {
    final repository = ref.read(nasSmartHomeRepositoryProvider);
    final saved = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder:
          (context) => _LinkageEditor(
            title: title,
            initialName: initialName,
            onSave: (name) async {
              if (!identical(
                repository,
                ref.read(nasSmartHomeRepositoryProvider),
              )) {
                throw StateError('NAS 家庭或账号已变化，请重新打开配置。');
              }
              ref.read(nasWriteAccessGuardProvider)();
              await save(name);
            },
            child: fields,
          ),
    );
    if (context.mounted && saved == true) {
      ref.invalidate(_configurationProvider);
      await ref.read(smartHomeControllerProvider.notifier).refresh();
    }
  }

  Future<void> _addUsage(
    BuildContext context,
    WidgetRef ref, {
    required Map<String, String> options,
    required bool recipe,
  }) {
    final repository = ref.read(nasSmartHomeRepositoryProvider);
    final rows = [_UsageRow()];
    return _edit(
      context,
      ref,
      title: recipe ? '新建耗材配方' : '新建耗材组',
      fields: _UsageFields(rows: rows, options: options, recipe: recipe),
      save: (name) async {
        if (recipe) {
          await repository.saveConsumableRecipe(
            NasHaConsumableRecipe(
              id: '',
              familyId: '',
              name: name,
              description: '',
              groups: [
                for (final row in rows)
                  NasHaConsumableRecipeGroup(
                    id: '',
                    recipeId: '',
                    groupId: row.id!,
                    quantity: row.quantity!,
                    unit: NasHaConsumableUnit.cycle,
                  ),
              ],
            ),
          );
        } else {
          await repository.saveConsumableGroup(
            NasHaConsumableGroup(
              id: '',
              familyId: '',
              name: name,
              description: '',
              items: [
                for (final row in rows)
                  NasHaConsumableGroupItem(
                    id: '',
                    groupId: '',
                    productId: row.id!,
                    quantity: row.quantity!,
                    unit: row.unit,
                  ),
              ],
            ),
          );
        }
      },
    );
  }

  Future<void> _editRule(
    BuildContext context,
    WidgetRef ref, {
    required List<NasHaEntity> entities,
    required Map<String, String> recipes,
    NasHaLinkageRule? rule,
  }) {
    final repository = ref.read(nasSmartHomeRepositoryProvider);
    final byId = {for (final entity in entities) entity.id: entity};
    final current =
        entities
            .where(
              (entity) =>
                  entity.integrationId == rule?.integrationId &&
                  entity.entityId == rule?.entityId,
            )
            .firstOrNull;
    final program =
        entities
            .where(
              (entity) =>
                  entity.integrationId == rule?.integrationId &&
                  entity.entityId == rule?.programEntityId,
            )
            .firstOrNull;
    final draft = _RuleDraft(
      entityId: current?.id,
      recipeId: recipes.containsKey(rule?.recipeId) ? rule?.recipeId : null,
      startState: rule?.startState ?? 'running',
      completeState: rule?.completeState ?? 'completed',
      enabled: rule?.enabled ?? true,
      programEntityId: program?.id,
      unavailableProgramEntity: program == null ? rule?.programEntityId : null,
      programAttribute: rule?.programAttribute ?? '',
      programRecipes: [
        for (final entry
            in rule?.programRecipes.entries ??
                const <MapEntry<String, String>>[])
          _ProgramRecipe(
            entry.key,
            recipes.containsKey(entry.value) ? entry.value : null,
          ),
      ],
    );
    return _edit(
      context,
      ref,
      title: rule == null ? '新建联动规则' : '编辑联动规则',
      initialName: rule?.name,
      fields: _RuleFields(
        draft: draft,
        entities: byId,
        recipes: recipes,
        readProgram:
            (entity) => repository.fetchEntityState(
              integrationId: entity.integrationId,
              entityId: entity.entityId,
            ),
      ),
      save: (name) async {
        final entity = byId[draft.entityId]!;
        await repository.saveLinkageRule(
          NasHaLinkageRule(
            id: rule?.id ?? '',
            familyId: '',
            name: name,
            integrationId: entity.integrationId,
            entityId: entity.entityId,
            applianceDomain: entity.domain,
            startState: draft.startState,
            completeState: draft.completeState,
            recipeId: draft.recipeId!,
            enabled: draft.enabled,
            requiresConfirmation: true,
            programEntityId: byId[draft.programEntityId]?.entityId,
            programAttribute:
                draft.programEntityId == null || draft.programAttribute.isEmpty
                    ? null
                    : draft.programAttribute,
            programRecipes: {
              if (draft.programEntityId != null)
                for (final row in draft.programRecipes)
                  row.value: row.recipeId!,
            },
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final account = ref.watch(nasAccountProvider);
    final role = account.family.current?.membership.role;
    final canManage =
        account.isAuthenticated &&
        account.family.hasFamily &&
        (role == 'owner' || role == 'admin');
    final writable = ref.watch(nasAppAccessProvider) == NasAppAccess.connected;
    final data = canManage ? ref.watch(_configurationProvider) : null;
    final inventory = canManage ? ref.watch(inventoryProvider) : null;

    return Scaffold(
      appBar: MomoAppBar.adaptive(
        context,
        title: const Text('设备耗材联动'),
        actions: [
          if (canManage)
            IconButton(
              tooltip: '刷新配置',
              onPressed: () => ref.invalidate(_configurationProvider),
              icon: const Icon(Icons.refresh_rounded),
            ),
        ],
      ),
      body:
          data == null
              ? const Center(child: Text('仅家庭创建者和管理员可配置耗材联动。'))
              : data.when(
                loading: () => const Center(child: CircularProgressIndicator()),
                error:
                    (error, _) => Center(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(_errorText(error, '读取耗材联动配置失败，请刷新重试。')),
                      ),
                    ),
                data: (config) {
                  final products = {
                    for (final item
                        in inventory?.valueOrNull ?? const <InventoryItem>[])
                      item.id: [
                        item.name,
                        if (item.brand?.isNotEmpty == true) item.brand!,
                        if (item.specification?.isNotEmpty == true)
                          item.specification!,
                      ].join(' · '),
                  };
                  final groups = {
                    for (final group in config.groups) group.id: group.name,
                  };
                  final recipes = {
                    for (final recipe in config.recipes) recipe.id: recipe.name,
                  };
                  final canEditRule =
                      writable &&
                      config.entities.isNotEmpty &&
                      recipes.isNotEmpty;
                  return ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                      if (!writable) const Text('NAS 当前不可写，请恢复连接后再修改。'),
                      _section(
                        '耗材组',
                        [
                          for (final group in config.groups)
                            ListTile(
                              title: Text(group.name),
                              subtitle: Text(
                                group.items
                                    .map(
                                      (item) =>
                                          '${products[item.productId] ?? '商品 ${item.productId}'} × ${item.quantity} ${_unitLabel(item.unit)}',
                                    )
                                    .join('\n'),
                              ),
                            ),
                          if (products.isEmpty)
                            Text(
                              inventory?.isLoading == true
                                  ? '正在读取家庭库存。'
                                  : inventory?.hasError == true
                                  ? '读取家庭库存失败。'
                                  : '请先添加商品并同步到 NAS。',
                            ),
                        ],
                        onAdd:
                            writable && products.isNotEmpty
                                ? () => _addUsage(
                                  context,
                                  ref,
                                  options: products,
                                  recipe: false,
                                )
                                : null,
                      ),
                      _section(
                        '耗材配方',
                        [
                          for (final recipe in config.recipes)
                            ListTile(
                              title: Text(recipe.name),
                              subtitle: Text(
                                recipe.groups
                                    .map(
                                      (group) =>
                                          '${groups[group.groupId] ?? group.groupId} × ${group.quantity}',
                                    )
                                    .join('\n'),
                              ),
                            ),
                          if (groups.isEmpty) const Text('请先新建耗材组。'),
                        ],
                        onAdd:
                            writable && groups.isNotEmpty
                                ? () => _addUsage(
                                  context,
                                  ref,
                                  options: groups,
                                  recipe: true,
                                )
                                : null,
                      ),
                      _section(
                        '联动规则',
                        [
                          for (final rule in config.rules)
                            ListTile(
                              title: Text(rule.name),
                              subtitle: Text(
                                '${rule.entityId} · ${recipes[rule.recipeId] ?? rule.recipeId}'
                                '\n${rule.enabled ? '已启用' : '已停用'}'
                                '${rule.programRecipes.isEmpty ? '' : '\n${rule.programRecipes.length} 个程序配方'}',
                              ),
                              trailing: const Icon(Icons.chevron_right),
                              onTap:
                                  canEditRule
                                      ? () => _editRule(
                                        context,
                                        ref,
                                        entities: config.entities,
                                        recipes: recipes,
                                        rule: rule,
                                      )
                                      : null,
                            ),
                          if (config.entities.isEmpty)
                            const Text('暂无可选实体。请在 HA 连接配置中核对目录和查看权限。'),
                          if (recipes.isEmpty) const Text('请先新建耗材配方。'),
                          const Text('修改用量时可新建耗材组和配方，再更新规则。已有建议仍使用原配方。'),
                        ],
                        onAdd:
                            canEditRule
                                ? () => _editRule(
                                  context,
                                  ref,
                                  entities: config.entities,
                                  recipes: recipes,
                                )
                                : null,
                      ),
                    ],
                  );
                },
              ),
    );
  }

  Widget _section(String title, List<Widget> children, {VoidCallback? onAdd}) =>
      Card(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(child: Text(title)),
                  TextButton.icon(
                    onPressed: onAdd,
                    icon: const Icon(Icons.add),
                    label: const Text('新建'),
                  ),
                ],
              ),
              ...children,
            ],
          ),
        ),
      );
}

class _RuleDraft {
  _RuleDraft({
    required this.entityId,
    required this.recipeId,
    required this.startState,
    required this.completeState,
    required this.enabled,
    required this.programEntityId,
    required this.unavailableProgramEntity,
    required this.programAttribute,
    required this.programRecipes,
  });

  String? entityId;
  String? recipeId;
  String startState;
  String completeState;
  bool enabled;
  String? programEntityId;
  String? unavailableProgramEntity;
  String programAttribute;
  final List<_ProgramRecipe> programRecipes;
}

class _ProgramRecipe {
  _ProgramRecipe(this.value, this.recipeId);

  String value;
  String? recipeId;
}

class _RuleFields extends StatefulWidget {
  const _RuleFields({
    required this.draft,
    required this.entities,
    required this.recipes,
    required this.readProgram,
  });

  final _RuleDraft draft;
  final Map<String, NasHaEntity> entities;
  final Map<String, String> recipes;
  final Future<NasHaEntityState> Function(NasHaEntity) readProgram;

  @override
  State<_RuleFields> createState() => _RuleFieldsState();
}

class _RuleFieldsState extends State<_RuleFields> {
  static const _none = '';
  static const _missing = 'unavailable';
  NasHaEntityState? _programState;
  String? _readError;
  bool _reading = false;
  int _readRequest = 0;

  void _clearProgramState() {
    _readRequest++;
    _programState = null;
    _readError = null;
    _reading = false;
  }

  Future<void> _readProgram(NasHaEntity entity) async {
    final request = ++_readRequest;
    setState(() {
      _reading = true;
      _readError = null;
    });
    try {
      final result = await widget.readProgram(entity);
      if (!mounted || request != _readRequest) return;
      setState(() => _programState = result);
    } catch (error) {
      if (!mounted || request != _readRequest) return;
      setState(() {
        _programState = null;
        _readError = _errorText(error, '暂时读不到程序实体，可手动填写 HA 状态值。');
      });
    } finally {
      if (mounted && request == _readRequest) setState(() => _reading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final draft = widget.draft;
    final cycle = widget.entities[draft.entityId];
    final program = widget.entities[draft.programEntityId];
    final options = _programState?.attributes['options'];
    final currentValue =
        draft.programAttribute.isEmpty
            ? _programState?.state
            : _programState?.attributes[draft.programAttribute];

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _choice(
          'HA 周期实体',
          {
            for (final entity in widget.entities.values)
              entity.id: '${entity.name} · ${entity.entityId}',
          },
          draft.entityId,
          (value) => setState(() {
            draft.entityId = value;
            if (widget.entities[value]?.integrationId !=
                program?.integrationId) {
              draft.programEntityId = null;
              draft.unavailableProgramEntity = null;
              _clearProgramState();
            }
          }),
        ),
        const SizedBox(height: 8),
        _choice(
          '默认耗材配方',
          widget.recipes,
          draft.recipeId,
          (value) => draft.recipeId = value,
        ),
        TextFormField(
          initialValue: draft.startState,
          decoration: const InputDecoration(labelText: '运行状态值'),
          validator: _validateState,
          onChanged: (value) => draft.startState = value.trim(),
        ),
        TextFormField(
          initialValue: draft.completeState,
          decoration: const InputDecoration(labelText: '完成状态值'),
          validator:
              (value) =>
                  _validateState(value) ??
                  (draft.startState == draft.completeState
                      ? '请选择与运行不同的状态'
                      : null),
          onChanged: (value) => draft.completeState = value.trim(),
        ),
        const SizedBox(height: 8),
        if (cycle != null)
          _choice(
            '洗涤程序来源',
            {
              _none: '使用默认配方',
              if (draft.unavailableProgramEntity case final missing?)
                _missing: '找不到 $missing',
              for (final entity in widget.entities.values)
                if (entity.integrationId == cycle.integrationId)
                  entity.id: '${entity.name} · ${entity.entityId}',
            },
            draft.programEntityId ??
                (draft.unavailableProgramEntity == null ? _none : _missing),
            (value) => setState(() {
              draft.programEntityId = value == _none ? null : value;
              draft.unavailableProgramEntity = null;
              if (draft.programEntityId != null &&
                  draft.programRecipes.isEmpty) {
                draft.programRecipes.add(_ProgramRecipe('', null));
              }
              _clearProgramState();
            }),
            validate: (value) => value == _missing ? '请重新选择程序来源' : null,
            key: ValueKey((
              cycle.integrationId,
              draft.programEntityId,
              draft.unavailableProgramEntity,
            )),
          ),
        if (program != null) ...[
          TextFormField(
            initialValue: draft.programAttribute,
            decoration: const InputDecoration(labelText: '程序属性名（可选）'),
            validator:
                (value) =>
                    program.id == cycle?.id && (value?.trim().isEmpty ?? true)
                        ? '使用周期实体时请填写程序属性名'
                        : null,
            onChanged:
                (value) =>
                    setState(() => draft.programAttribute = value.trim()),
          ),
          if (program.isVisible)
            TextButton(
              onPressed: _reading ? null : () => _readProgram(program),
              child: Text(_reading ? '读取中…' : '读取 HA 当前程序'),
            ),
          if (_readError != null) Text(_readError!),
          if (currentValue != null) Text('当前值：$currentValue'),
          if (draft.programAttribute.isEmpty && options is List)
            Text('可选值：${options.whereType<String>().join('、')}'),
          for (final row in draft.programRecipes)
            Padding(
              key: ObjectKey(row),
              padding: const EdgeInsets.only(top: 8),
              child: Column(
                children: [
                  TextFormField(
                    initialValue: row.value,
                    decoration: const InputDecoration(labelText: '程序值'),
                    validator:
                        (value) =>
                            _validateState(value) ??
                            (draft.programRecipes
                                        .where(
                                          (item) => item.value == row.value,
                                        )
                                        .length >
                                    1
                                ? '此程序已有配方'
                                : null),
                    onChanged: (value) => row.value = value.trim(),
                  ),
                  _choice(
                    '程序配方',
                    widget.recipes,
                    row.recipeId,
                    (value) => row.recipeId = value,
                  ),
                  if (draft.programRecipes.length > 1)
                    TextButton(
                      onPressed:
                          () =>
                              setState(() => draft.programRecipes.remove(row)),
                      child: const Text('移除此程序'),
                    ),
                ],
              ),
            ),
          if (draft.programRecipes.length < 40)
            TextButton.icon(
              onPressed:
                  () => setState(
                    () => draft.programRecipes.add(_ProgramRecipe('', null)),
                  ),
              icon: const Icon(Icons.add),
              label: const Text('添加程序配方'),
            ),
          const Text('读取失败或程序未配置配方时，使用默认配方。'),
        ],
        SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          title: const Text('启用规则'),
          value: draft.enabled,
          onChanged: (value) => setState(() => draft.enabled = value),
        ),
        const Text('填写 HA 的实际状态值。只有观察到运行和完成，才会生成待确认建议。'),
      ],
    );
  }

  String? _validateState(String? value) {
    final state = value?.trim() ?? '';
    if (state.isEmpty) return '请输入 HA 状态值';
    if (utf8.encode(state).length > 240 ||
        const {'unknown', 'unavailable'}.contains(state.toLowerCase())) {
      return '请输入有效的 HA 状态值';
    }
    return null;
  }
}

class _LinkageEditor extends StatefulWidget {
  const _LinkageEditor({
    required this.title,
    required this.onSave,
    required this.child,
    this.initialName,
  });

  final String title;
  final String? initialName;
  final Future<void> Function(String) onSave;
  final Widget child;

  @override
  State<_LinkageEditor> createState() => _LinkageEditorState();
}

class _LinkageEditorState extends State<_LinkageEditor> {
  final _form = GlobalKey<FormState>();
  late String _name = widget.initialName ?? '';
  bool _saving = false;
  String? _error;

  Future<void> _save() async {
    if (_saving || !_form.currentState!.validate()) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.onSave(_name.trim());
      if (mounted) Navigator.of(context).pop(true);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = _errorText(error, '保存失败，请刷新列表核对后重试。');
      });
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      title: Text(widget.title),
      scrollable: true,
      content: AbsorbPointer(
        absorbing: _saving,
        child: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextFormField(
                initialValue: widget.initialName,
                decoration: const InputDecoration(labelText: '名称'),
                onChanged: (value) => _name = value,
                validator: (value) {
                  final name = value?.trim() ?? '';
                  if (name.isEmpty) return '请输入名称';
                  if (utf8.encode(name).length > 120) return '名称过长';
                  return null;
                },
              ),
              const SizedBox(height: 8),
              widget.child,
              if (_error != null)
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving ? null : _save,
          child: Text(_saving ? '保存中…' : '保存'),
        ),
      ],
    ),
  );
}

class _UsageRow {
  String? id;
  int? quantity = 1;
  NasHaConsumableUnit unit = NasHaConsumableUnit.piece;
}

class _UsageFields extends StatefulWidget {
  const _UsageFields({
    required this.rows,
    required this.options,
    required this.recipe,
  });

  final List<_UsageRow> rows;
  final Map<String, String> options;
  final bool recipe;

  @override
  State<_UsageFields> createState() => _UsageFieldsState();
}

class _UsageFieldsState extends State<_UsageFields> {
  @override
  Widget build(BuildContext context) {
    final rows = widget.rows;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final row in rows)
          Column(
            key: ObjectKey(row),
            children: [
              _choice(
                widget.recipe ? '耗材组' : '库存商品',
                widget.options,
                row.id,
                (value) => row.id = value,
                validate:
                    (value) =>
                        value != null &&
                                rows
                                        .where((entry) => entry.id == value)
                                        .length >
                                    1
                            ? '已选择这一项'
                            : null,
              ),
              TextFormField(
                initialValue: '1',
                decoration: InputDecoration(
                  labelText: widget.recipe ? '组数' : '每组用量',
                ),
                keyboardType: TextInputType.number,
                onChanged: (value) => row.quantity = int.tryParse(value.trim()),
                validator:
                    (_) =>
                        (row.quantity ?? 0) < 1 || row.quantity! > 2147483647
                            ? '请输入有效的正整数'
                            : null,
              ),
              if (!widget.recipe)
                DropdownButtonFormField<NasHaConsumableUnit>(
                  isExpanded: true,
                  initialValue: row.unit,
                  decoration: const InputDecoration(labelText: '库存计量单位'),
                  items: [
                    for (final unit in NasHaConsumableUnit.values)
                      DropdownMenuItem(
                        value: unit,
                        child: Text(_unitLabel(unit)),
                      ),
                  ],
                  onChanged: (unit) {
                    if (unit != null) row.unit = unit;
                  },
                ),
              if (rows.length > 1)
                TextButton(
                  onPressed: () => setState(() => rows.remove(row)),
                  child: const Text('移除此项'),
                ),
            ],
          ),
        if (rows.length < widget.options.length)
          TextButton.icon(
            onPressed: () => setState(() => rows.add(_UsageRow())),
            icon: const Icon(Icons.add),
            label: Text(widget.recipe ? '添加耗材组' : '添加商品'),
          ),
        if (!widget.recipe) const Text('组内每项商品都会计入建议，请按库存单位填写用量。'),
      ],
    );
  }
}

Widget _choice(
  String label,
  Map<String, String> options,
  String? value,
  ValueChanged<String?> onChanged, {
  String? Function(String?)? validate,
  Key? key,
}) => DropdownButtonFormField<String>(
  key: key,
  initialValue: value,
  isExpanded: true,
  decoration: InputDecoration(labelText: label),
  items: [
    for (final item in options.entries)
      DropdownMenuItem(
        value: item.key,
        child: Text(item.value, overflow: TextOverflow.ellipsis),
      ),
  ],
  onChanged: onChanged,
  validator: (value) => value == null ? '请选择' : validate?.call(value),
);

String _unitLabel(NasHaConsumableUnit unit) => switch (unit) {
  NasHaConsumableUnit.piece => '件',
  NasHaConsumableUnit.capsule => '颗',
  NasHaConsumableUnit.tablet => '片',
  NasHaConsumableUnit.load => '次用量',
  NasHaConsumableUnit.cycle => '周期',
};

String _errorText(Object error, String fallback) => switch (error) {
  NasApiError(:final message) => message,
  StateError(:final message) => message,
  _ => fallback,
};
