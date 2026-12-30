import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/momo_typography.dart';
import '../../domain/inventory/calendar_date.dart';
import '../../domain/models/chore_models.dart';
import '../../services/calendar_sync_service.dart';
import '../controllers/providers.dart';

class CalendarSyncDialog extends ConsumerStatefulWidget {
  const CalendarSyncDialog({super.key});

  static Future<void> show(BuildContext context) {
    return showDialog(
      context: context,
      builder: (context) => const CalendarSyncDialog(),
    );
  }

  @override
  ConsumerState<CalendarSyncDialog> createState() => _CalendarSyncDialogState();
}

class _CalendarSyncDialogState extends ConsumerState<CalendarSyncDialog> {
  CalendarSyncRange _range = CalendarSyncRange.days60;
  bool _includeExpiring = true;
  bool _includeExpired = true;
  bool _includeLowStock = true;
  bool _includeChores = true;
  bool _isExporting = false;
  String? _status;
  final _shareAnchor = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final android = theme.platform == TargetPlatform.android;

    return AlertDialog(
      title: Row(
        children: [
          Icon(
            Icons.calendar_month_rounded,
            color: theme.colorScheme.primary,
            size: 24,
          ),
          const SizedBox(width: 8),
          const Expanded(child: Text('提醒日历')),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              android
                  ? '可在系统日历中逐条保存；批量导入请导出 ICS 文件。'
                  : '导出 ICS 文件，再用支持导入的日历应用打开。',
              style: TextStyle(
                fontSize: MomoTextSize.body,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            const Text(
              '选择时间范围：',
              style: TextStyle(
                fontSize: MomoTextSize.body,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                _buildRangeChip(CalendarSyncRange.days30),
                _buildRangeChip(CalendarSyncRange.days60),
                _buildRangeChip(CalendarSyncRange.days90),
                _buildRangeChip(CalendarSyncRange.all),
              ],
            ),
            const SizedBox(height: 16),
            const Text(
              '选择日程类型：',
              style: TextStyle(
                fontSize: MomoTextSize.body,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 4),
            CheckboxListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('临期物品预警 (到期前及当天提醒)'),
              value: _includeExpiring,
              onChanged:
                  (val) => setState(() => _includeExpiring = val ?? true),
            ),
            CheckboxListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('已过期物品待清理'),
              value: _includeExpired,
              onChanged: (val) => setState(() => _includeExpired = val ?? true),
            ),
            CheckboxListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('低库存需补充物品'),
              value: _includeLowStock,
              onChanged:
                  (val) => setState(() => _includeLowStock = val ?? true),
            ),
            CheckboxListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('周期循环家务 (床单/浴巾/滤芯等)'),
              value: _includeChores,
              onChanged: (val) => setState(() => _includeChores = val ?? true),
            ),
            if (_status case final status?)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Semantics(liveRegion: true, child: Text(status)),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isExporting ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        TextButton(
          key: _shareAnchor,
          onPressed: _isExporting ? null : () => _withEvents(_share),
          child: const Text('分享 ICS'),
        ),
        if (android || theme.platform == TargetPlatform.iOS)
          TextButton(
            onPressed: _isExporting ? null : () => _withEvents(_save),
            child: const Text('保存 ICS'),
          ),
        if (android)
          FilledButton.icon(
            onPressed: _isExporting ? null : () => _withEvents(_openCalendar),
            icon: const Icon(Icons.event_available_outlined, size: 18),
            label: const Text('添加到日历'),
          ),
      ],
    );
  }

  Widget _buildRangeChip(CalendarSyncRange range) {
    final isSelected = _range == range;
    return ChoiceChip(
      label: Text(
        range.label,
        style: const TextStyle(fontSize: MomoTextSize.caption),
      ),
      selected: isSelected,
      onSelected: (selected) {
        if (selected) {
          setState(() => _range = range);
        }
      },
    );
  }

  Future<void> _withEvents(
    Future<void> Function(List<CalendarSyncEvent>) action,
  ) async {
    if (_isExporting) return;
    setState(() => _isExporting = true);
    _showMessage('正在准备日程…');
    try {
      final options = CalendarSyncOptions(
        range: _range,
        includeExpiring: _includeExpiring,
        includeExpired: _includeExpired,
        includeLowStock: _includeLowStock,
        includeChores: _includeChores,
      );
      final items = await ref.read(inventoryProvider.future);
      if (!mounted) return;
      final chores =
          options.includeChores
              ? await ref.read(choresProvider.future)
              : const <ChoreItem>[];
      if (!mounted) return;
      final zone = await ref.read(familyTimeZoneProvider.future);
      if (!mounted) return;
      final events = CalendarSyncService.buildEvents(
        items: items,
        familyTimeZone: zone,
        options: options,
        chores: chores,
        now: ref.read(calendarClockProvider)(),
      );
      if (events.isEmpty) {
        _showMessage('当前筛选没有可导出的日程。');
        return;
      }
      _showMessage(null);
      await action(events);
    } catch (_) {
      if (mounted) _showMessage('无法处理日历日程，请重试。');
    } finally {
      if (mounted) setState(() => _isExporting = false);
    }
  }

  Future<void> _share(List<CalendarSyncEvent> events) async {
    final box = _shareAnchor.currentContext?.findRenderObject() as RenderBox?;
    await CalendarSyncService.shareCalendar(
      events,
      sharePositionOrigin:
          box == null ? null : box.localToGlobal(Offset.zero) & box.size,
    );
  }

  Future<void> _save(List<CalendarSyncEvent> events) async {
    final saved = await CalendarSyncService.saveCalendar(events);
    if (mounted && saved != null) _showMessage('已保存日历文件。');
  }

  Future<void> _openCalendar(List<CalendarSyncEvent> events) async {
    final event = await showDialog<CalendarSyncEvent>(
      context: context,
      builder:
          (context) => AlertDialog(
            title: const Text('选择日程'),
            content: SizedBox(
              width: 360,
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: events.length,
                itemBuilder: (context, index) {
                  final event = events[index];
                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(event.title),
                    subtitle: Text(
                      '${CalendarDate.encode(event.date)}\n${event.description}',
                    ),
                    onTap: () => Navigator.pop(context, event),
                  );
                },
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消'),
              ),
            ],
          ),
    );
    if (!mounted || event == null) return;
    if (!await CalendarSyncService.openAndroidCalendar(event) && mounted) {
      _showMessage('找不到可添加日程的日历应用。可保存或分享 ICS 文件。');
    }
  }

  void _showMessage(String? message) => setState(() => _status = message);
}
