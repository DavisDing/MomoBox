import '../../app/momo_typography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'app_feedback.dart';
import 'momo_components.dart';

import '../../domain/inventory/calendar_date.dart';
import '../../domain/models/chore_models.dart';
import '../controllers/providers.dart';

Future<void> runChoreAction(
  BuildContext context,
  Future<void> Function() action,
) async {
  try {
    await action();
  } on StateError catch (error) {
    if (context.mounted) {
      showAppSnackBar(context, SnackBar(content: Text(error.message)));
    }
  }
}

class ChoresSheet extends ConsumerStatefulWidget {
  const ChoresSheet({super.key});

  static void show(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => const ChoresSheet(),
    );
  }

  @override
  ConsumerState<ChoresSheet> createState() => _ChoresSheetState();
}

class _ChoresSheetState extends ConsumerState<ChoresSheet> {
  String _searchKeyword = '';
  String _selectedCategory = '全部';

  @override
  Widget build(BuildContext context) {
    final choresAsync = ref.watch(choresProvider);
    final today = ref.watch(familyTodayProvider);

    return DraggableScrollableSheet(
      initialChildSize: 0.88,
      minChildSize: 0.5,
      maxChildSize: 0.95,
      expand: false,
      builder: (context, scrollController) {
        return SafeArea(
          top: false,
          child: Column(
            children: [
              // 拖拽条
              Center(
                child: Container(
                  margin: const EdgeInsets.only(top: 10, bottom: 8),
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey.withValues(alpha: 0.4),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              // 顶栏
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Row(
                  children: [
                    Icon(Icons.repeat_rounded, color: Theme.of(context).colorScheme.primary, size: 24),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        '周期循环提醒',
                        style: TextStyle(fontSize: MomoTextSize.section, fontWeight: FontWeight.bold),
                      ),
                    ),
                    IconButton(
                      tooltip: '添加新提醒',
                      icon: Icon(Icons.add_circle_outline_rounded, color: Theme.of(context).colorScheme.primary),
                      onPressed: () => _showChoreEditDialog(context),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
              ),

              // 搜索与分类过滤栏（查）
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                child: TextField(
                  decoration: InputDecoration(
                    hintText: '搜索周期提醒事项或备注...',
                    prefixIcon: const Icon(Icons.search, size: 20),
                    suffixIcon: _searchKeyword.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.clear, size: 18),
                            onPressed: () => setState(() => _searchKeyword = ''),
                          )
                        : null,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    isDense: true,
                  ),
                  onChanged: (val) => setState(() => _searchKeyword = val.trim()),
                ),
              ),
              const SizedBox(height: 6),

              // 分类筛选小胶囊
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  children: ['全部', '家居清洁', '个人卫生', '耗材更换', '设备维护'].map((cat) {
                    final isSelected = _selectedCategory == cat;
                    return Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: FilterChip(
                        label: Text(cat, style: const TextStyle(fontSize: MomoTextSize.caption)),
                        selected: isSelected,
                        visualDensity: VisualDensity.compact,
                        onSelected: (_) => setState(() => _selectedCategory = cat),
                      ),
                    );
                  }).toList(),
                ),
              ),

              const SizedBox(height: 6),
              const Divider(height: 1),

              // 列表
              Expanded(
                child: choresAsync.when(
                  loading: () => const Center(child: CircularProgressIndicator()),
                  error: (e, _) => Center(child: Text('加载失败：$e')),
                  data: (allChores) {
                    // 根据搜索词和类别过滤（查）
                    final chores = allChores.where((item) {
                      final matchCategory = _selectedCategory == '全部' || item.category == _selectedCategory;
                      final matchKeyword = _searchKeyword.isEmpty ||
                          item.title.contains(_searchKeyword) ||
                          (item.notes != null && item.notes!.contains(_searchKeyword));
                      return matchCategory && matchKeyword;
                    }).toList();

                    if (chores.isEmpty) {
                      return Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.check_circle_outline_rounded, size: 48, color: Colors.grey),
                            const SizedBox(height: 12),
                            Text(
                              _searchKeyword.isNotEmpty || _selectedCategory != '全部'
                                  ? '未找到符合条件的周期提醒'
                                  : '暂无周期提醒',
                              style: const TextStyle(color: Colors.grey),
                            ),
                            const SizedBox(height: 8),
                            FilledButton.tonal(
                              onPressed: () => _showChoreEditDialog(context),
                              child: const Text('添加一项（如换床单、洗浴巾）'),
                            ),
                          ],
                        ),
                      );
                    }

                    return ListView.separated(
                      controller: scrollController,
                      padding: const EdgeInsets.all(16),
                      itemCount: chores.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 12),
                      itemBuilder: (context, index) =>
                          _buildChoreCard(context, chores[index], today),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildChoreCard(BuildContext context, ChoreItem item, DateTime now) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final isDue = item.isDue(today: now);
    final days = item.daysUntil(today: now);
    final (status, statusColor) = switch ((item.isEnabled, isDue, days)) {
      (false, _, _) => ('已暂停', colors.onSurfaceVariant),
      (true, true, < 0) => ('已逾期 ${-days} 天', colors.error),
      (true, true, _) => ('今日待办', colors.error),
      _ => ('还有 $days 天到期', colors.primary),
    };
    final notes = item.notes;
    final detailStyle = theme.textTheme.bodySmall?.copyWith(
      color: colors.onSurfaceVariant,
    );

    return MomoCard(
      key: ValueKey(item.id),
      margin: EdgeInsets.zero,
      onTap: () => _showChoreEditDialog(context, item: item),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    item.title,
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: item.isEnabled ? null : colors.onSurfaceVariant,
                      decoration: item.isEnabled
                          ? null
                          : TextDecoration.lineThrough,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _buildChoreMenu(context, item),
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: colors.primary.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  child: Text(
                    item.category,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: colors.primary,
                    ),
                  ),
                ),
              ),
              Text('频率：${item.repeatDescription}', style: detailStyle),
            ],
          ),
          if (notes != null && notes.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              notes,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 8),
          const Divider(height: 1),
          const SizedBox(height: 8),
          OverflowBar(
            alignment: MainAxisAlignment.spaceBetween,
            spacing: 8,
            overflowSpacing: 8,
            children: [
              Text(
                status,
                style: theme.textTheme.labelLarge?.copyWith(color: statusColor),
              ),
              FilledButton.tonalIcon(
                icon: const Icon(Icons.check, size: 16),
                label: const Text(
                  '标记完成',
                  style: TextStyle(fontSize: MomoTextSize.body),
                ),
                onPressed: () => runChoreAction(context, () async {
                  final done = await ref.read(choreServiceProvider).completeChore(item.id);
                  if (context.mounted && done != null) {
                    showAppSnackBar(
                      context,
                      SnackBar(
                        content: Text(
                          '已完成「${item.title}」，下次提醒为 ${CalendarDate.encode(done.nextDueDate)}。',
                        ),
                        duration: const Duration(seconds: 2),
                      ),
                    );
                  }
                }),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildChoreMenu(BuildContext context, ChoreItem item) {
    final colors = Theme.of(context).colorScheme;
    return PopupMenuButton<String>(
      tooltip: '更多操作',
      icon: Icon(
        Icons.more_vert_rounded,
        size: 20,
        color: colors.onSurfaceVariant,
      ),
      onSelected: (action) async {
        switch (action) {
          case 'edit':
            _showChoreEditDialog(context, item: item);
          case 'toggle':
            await runChoreAction(context, () => ref
                .read(choreServiceProvider)
                .toggleChore(item.id, !item.isEnabled));
          case 'delete':
            _confirmDeleteChore(context, item);
        }
      },
      itemBuilder: (_) => [
        const PopupMenuItem(
          value: 'edit',
          child: Row(
            children: [
              Icon(Icons.edit_outlined, size: 18),
              SizedBox(width: 8),
              Flexible(child: Text('编辑详情')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'toggle',
          child: Row(
            children: [
              Icon(
                item.isEnabled
                    ? Icons.pause_circle_outline
                    : Icons.play_circle_outline,
                size: 18,
              ),
              const SizedBox(width: 8),
              Flexible(child: Text(item.isEnabled ? '暂停提醒' : '启用提醒')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'delete',
          child: Row(
            children: [
              Icon(Icons.delete_outline, size: 18, color: colors.error),
              const SizedBox(width: 8),
              Flexible(
                child: Text('删除提醒', style: TextStyle(color: colors.error)),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 确认删除周期提醒
  void _confirmDeleteChore(BuildContext context, ChoreItem item) {
    showDialog<void>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: const Text('删除周期提醒'),
        content: Text('确定要删除周期提醒「${item.title}」吗？此操作无法撤销。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx),
            child: const Text('取消'),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
            onPressed: () => runChoreAction(context, () async {
              Navigator.pop(dialogCtx);
              await ref.read(choreServiceProvider).deleteChore(item.id);
              if (context.mounted) {
                showAppSnackBar(context,
                  SnackBar(content: Text('已删除「${item.title}」')),
                );
              }
            }),
            child: const Text('删除'),
          ),
        ],
      ),
    );
  }

  /// 添加（增）或编辑（改）周期提醒
  void _showChoreEditDialog(BuildContext context, {ChoreItem? item}) {
    final isEditing = item != null;
    final titleController = TextEditingController(text: item?.title ?? '');
    final notesController = TextEditingController(text: item?.notes ?? '');
    var category = item?.category ?? '家居清洁';
    var interval = item?.repeatInterval ?? ChoreRepeatInterval.weekly;
    final today = ref.read(familyTodayProvider);
    var nextDueDate = item?.nextDueDate ?? interval.nextAfter(today);

    showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(
            isEditing ? '编辑周期提醒' : '添加周期提醒',
            style: const TextStyle(fontSize: MomoTextSize.section, fontWeight: FontWeight.bold),
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: titleController,
                  decoration: const InputDecoration(
                    labelText: '事项名称 *',
                    hintText: '如：更换床单、清洗浴巾、换滤芯',
                  ),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  isExpanded: true,
                  initialValue: category,
                  decoration: const InputDecoration(labelText: '类别'),
                  items: const [
                    DropdownMenuItem(value: '家居清洁', child: Text('家居清洁', overflow: TextOverflow.ellipsis)),
                    DropdownMenuItem(value: '个人卫生', child: Text('个人卫生', overflow: TextOverflow.ellipsis)),
                    DropdownMenuItem(value: '耗材更换', child: Text('耗材更换', overflow: TextOverflow.ellipsis)),
                    DropdownMenuItem(value: '设备维护', child: Text('设备维护', overflow: TextOverflow.ellipsis)),
                  ],
                  onChanged: (val) {
                    if (val != null) setDialogState(() => category = val);
                  },
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<ChoreRepeatInterval>(
                  isExpanded: true,
                  initialValue: interval,
                  decoration: const InputDecoration(labelText: '重复周期'),
                  items: const [
                    DropdownMenuItem(value: ChoreRepeatInterval.daily, child: Text('每天', overflow: TextOverflow.ellipsis)),
                    DropdownMenuItem(value: ChoreRepeatInterval.weekly, child: Text('每周 (7天)', overflow: TextOverflow.ellipsis)),
                    DropdownMenuItem(value: ChoreRepeatInterval.biweekly, child: Text('每两周 (14天)', overflow: TextOverflow.ellipsis)),
                    DropdownMenuItem(value: ChoreRepeatInterval.monthly, child: Text('每月', overflow: TextOverflow.ellipsis)),
                    DropdownMenuItem(value: ChoreRepeatInterval.quarterly, child: Text('每季度', overflow: TextOverflow.ellipsis)),
                  ],
                  onChanged: (val) {
                    if (val != null) {
                      setDialogState(() {
                        interval = val;
                        nextDueDate = val.nextAfter(ref.read(familyTodayProvider));
                      });
                    }
                  },
                ),
                const SizedBox(height: 12),
                // 下一次提醒日期选择
                InkWell(
                  onTap: () async {
                    final first = DateTime(today.year - 1, today.month, today.day);
                    final last = DateTime(today.year + 10, today.month, today.day);
                    final picked = await showDatePicker(
                      context: context,
                      initialDate: nextDueDate,
                      currentDate: today,
                      firstDate: nextDueDate.isBefore(first) ? nextDueDate : first,
                      lastDate: nextDueDate.isAfter(last) ? nextDueDate : last,
                    );
                    if (picked != null) {
                      setDialogState(() => nextDueDate = picked);
                    }
                  },
                  borderRadius: BorderRadius.circular(12),
                  child: InputDecorator(
                    decoration: const InputDecoration(
                      labelText: '下次提醒日期',
                      suffixIcon: Icon(Icons.calendar_today_outlined, size: 18),
                    ),
                    child: Text(
                      '${nextDueDate.year}-${nextDueDate.month.toString().padLeft(2, "0")}-${nextDueDate.day.toString().padLeft(2, "0")}',
                      style: const TextStyle(fontSize: MomoTextSize.body),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: notesController,
                  decoration: const InputDecoration(
                    labelText: '备注说明',
                    hintText: '注意事项或操作要点',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            if (isEditing)
              TextButton(
                style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
                onPressed: () {
                  Navigator.pop(dialogContext);
                  _confirmDeleteChore(context, item);
                },
                child: const Text('删除'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => runChoreAction(dialogContext, () async {
                final title = titleController.text.trim();
                if (title.isEmpty) return;

                if (isEditing) {
                  await ref.read(choreServiceProvider).updateChore(
                        id: item.id,
                        title: title,
                        category: category,
                        repeatInterval: interval,
                        nextDueDate: nextDueDate,
                        notes: notesController.text.trim(),
                      );
                } else {
                  await ref.read(choreServiceProvider).addChore(
                        title: title,
                        category: category,
                        repeatInterval: interval,
                        nextDueDate: nextDueDate,
                        notes: notesController.text.trim(),
                      );
                }

                if (dialogContext.mounted) {
                  Navigator.pop(dialogContext);
                }
              }),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
  }
}
