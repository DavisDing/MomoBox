import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../domain/inventory/calendar_date.dart';
import '../domain/inventory/expiry_rules.dart';
import '../domain/models/chore_models.dart';
import '../domain/models/inventory_models.dart';

/// 日历同步选项
enum CalendarSyncRange {
  days30(30, '近 30 天'),
  days60(60, '近 60 天'),
  days90(90, '近 90 天'),
  all(365, '全部时间 (1年内)');

  const CalendarSyncRange(this.days, this.label);
  final int days;
  final String label;
}

class CalendarSyncOptions {
  const CalendarSyncOptions({
    this.range = CalendarSyncRange.days60,
    this.includeExpiring = true,
    this.includeExpired = true,
    this.includeLowStock = true,
    this.includeChores = true,
  });

  final CalendarSyncRange range;
  final bool includeExpiring;
  final bool includeExpired;
  final bool includeLowStock;
  final bool includeChores;
}

class CalendarSyncEvent {
  const CalendarSyncEvent({
    required this.uid,
    required this.date,
    required this.title,
    required this.description,
    required this.alarmTitle,
    this.advanceAlarmTitle,
    this.recurrence,
    this.familyTimeZone,
  });

  final String uid;
  final DateTime date;
  final String title;
  final String description;
  final String alarmTitle;
  final String? advanceAlarmTitle;
  final String? recurrence;
  final String? familyTimeZone;

  DateTime get endDate => ExpiryRules.addCalendarDays(date, 1);
}

class CalendarSyncService {
  static const _fileName = 'momobox_reminders.ics';
  static const _calendarChannel = MethodChannel(
    'com.example.momo_box/calendar',
  );

  static List<CalendarSyncEvent> buildEvents({
    required List<InventoryItem> items,
    required CalendarSyncOptions options,
    List<ChoreItem> chores = const [],
    String? familyTimeZone,
    DateTime? now,
  }) {
    final zone = familyTimeZone ?? items.firstOrNull?.familyTimeZone;
    final today = CalendarDate.today(
      timeZone: zone,
      instant: now,
    );
    final limitDate = ExpiryRules.addCalendarDays(today, options.range.days);
    final events = <CalendarSyncEvent>[];

    for (final item in items) {
      if (!item.reminderPolicy.enabled) continue;
      if (options.includeLowStock && item.isLowStock) {
        final title = '[补货提醒] ${item.name} 库存偏低';
        events.add(
          CalendarSyncEvent(
            familyTimeZone: zone,
            uid: 'momobox-lowstock-${item.id}@momobox.local',
            date: ExpiryRules.addCalendarDays(today, 1),
            title: title,
            description: [
              '物品：${item.name}',
              '当前库存：${item.totalStock} ${item.unit}',
              '预警阈值：${item.lowStockThreshold} ${item.unit}',
              '存放位置：${item.location ?? '未标注'}',
              '请及时补充库存。',
            ].join('\n'),
            alarmTitle: title,
          ),
        );
      }

      for (final batch in item.activeBatches) {
        final expiry = batch.expiryDate;
        if (expiry == null) continue;
        final expiryDay = DateTime(expiry.year, expiry.month, expiry.day);
        if (expiryDay.isAfter(limitDate)) continue;

        final expired = expiryDay.isBefore(today);
        if (expired ? !options.includeExpired : !options.includeExpiring) {
          continue;
        }
        events.add(
          CalendarSyncEvent(
            familyTimeZone: zone,
            uid: 'momobox-expiring-${batch.id}@momobox.local',
            date: expired ? today : expiryDay,
            title:
                expired
                    ? '[已过期] ${item.name} (批次:${batch.batchNo ?? '默认'})'
                    : '[到期提醒] ${item.name} 批次到期',
            description: [
              '物品：${item.name}',
              if (!expired) '批次：${batch.batchNo ?? '默认'}',
              '到期日：${CalendarDate.encode(expiryDay)}',
              '剩余数量：${batch.remainingQuantity} ${item.unit}',
              '位置：${item.location ?? '未标注'}',
              expired ? '物品已过期，请及时清理或更换。' : '请尽快使用完毕。',
            ].join('\n'),
            alarmTitle: expired ? '[已过期] ${item.name}' : '[今日到期] ${item.name}',
            advanceAlarmTitle: expired ? null : '[即将到期] ${item.name}',
          ),
        );
      }
    }

    if (options.includeChores) {
      for (final chore in chores.where((chore) => chore.isEnabled)) {
        events.add(
          CalendarSyncEvent(
            familyTimeZone: zone,
            uid: 'momobox-chore-${chore.id}@momobox.local',
            date: chore.nextDueDate,
            title: '[周期家务] ${chore.title}',
            description: [
              '周期家务：${chore.title}',
              '类别：${chore.category}',
              '循环频率：${chore.repeatDescription}',
              if (chore.notes case final notes? when notes.isNotEmpty)
                '备注：$notes',
            ].join('\n'),
            alarmTitle: '[家务提醒] ${chore.title}',
            recurrence: switch (chore.repeatInterval) {
              ChoreRepeatInterval.daily => 'FREQ=DAILY;INTERVAL=1',
              ChoreRepeatInterval.weekly => 'FREQ=WEEKLY;INTERVAL=1',
              ChoreRepeatInterval.biweekly => 'FREQ=WEEKLY;INTERVAL=2',
              ChoreRepeatInterval.monthly => _monthlyRule(chore.nextDueDate, 1),
              ChoreRepeatInterval.quarterly => _monthlyRule(chore.nextDueDate, 3),
            },
          ),
        );
      }
    }

    return events;
  }

  static String _monthlyRule(DateTime start, int months) {
    final rule = 'FREQ=MONTHLY;INTERVAL=$months';
    if (start.day <= 28) return rule;
    // A bare monthly rule skips short months. Select the last valid
    // candidate without moving later occurrences past the original day.
    final days = [for (var d = 28; d <= start.day; d++) d];
    return '$rule;BYMONTHDAY=${days.join(",")};BYSETPOS=-1';
  }

  static String buildIcsContent({
    required List<InventoryItem> items,
    required CalendarSyncOptions options,
    List<ChoreItem> chores = const [],
    String? familyTimeZone,
    DateTime? now,
  }) {
    final reference = now ?? DateTime.now();
    return _encodeIcs(
      buildEvents(
        items: items,
        options: options,
        chores: chores,
        familyTimeZone: familyTimeZone,
        now: reference,
      ),
      reference,
    );
  }

  static String _encodeIcs(List<CalendarSyncEvent> events, DateTime now) {
    final dtStamp = _formatUtc(now.toUtc());
    final buffer =
        StringBuffer()
          ..writeln('BEGIN:VCALENDAR')
          ..writeln('VERSION:2.0')
          ..writeln('PRODID:-//MomoBox//Household Inventory Calendar//CN')
          ..writeln('CALSCALE:GREGORIAN')
          ..writeln('METHOD:PUBLISH')
          ..writeln('X-WR-CALNAME:嬷嬷的小箱子备忘');
    if (events.firstOrNull?.familyTimeZone case final zone?) {
      _writeTextProperty(buffer, 'X-WR-TIMEZONE', zone);
    }

    for (final event in events) {
      buffer.writeln('BEGIN:VEVENT');
      _writeTextProperty(buffer, 'UID', event.uid);
      buffer.writeln('DTSTAMP:$dtStamp');
      buffer.writeln('DTSTART;VALUE=DATE:${_formatDateOnly(event.date)}');
      buffer.writeln('DTEND;VALUE=DATE:${_formatDateOnly(event.endDate)}');
      _writeTextProperty(buffer, 'SUMMARY', event.title);
      _writeTextProperty(buffer, 'DESCRIPTION', event.description);
      if (event.recurrence != null) buffer.writeln('RRULE:${event.recurrence}');
      if (event.advanceAlarmTitle case final title?) {
        _writeAlarm(buffer, title, '-P3D');
      }
      _writeAlarm(buffer, event.alarmTitle, 'PT9H');
      buffer.writeln('END:VEVENT');
    }

    buffer.writeln('END:VCALENDAR');
    return buffer.toString().replaceAll('\n', '\r\n');
  }

  static void _writeAlarm(StringBuffer buffer, String title, String trigger) {
    buffer.writeln('BEGIN:VALARM');
    buffer.writeln('ACTION:DISPLAY');
    _writeTextProperty(buffer, 'DESCRIPTION', title);
    buffer.writeln('TRIGGER:$trigger');
    buffer.writeln('END:VALARM');
  }

  static Future<String?> saveCalendar(List<CalendarSyncEvent> events) =>
      FilePicker.platform.saveFile(
        fileName: _fileName,
        bytes: utf8.encode(_encodeIcs(events, DateTime.now())),
      );

  static Future<void> shareCalendar(
    List<CalendarSyncEvent> events, {
    Rect? sharePositionOrigin,
  }) async {
    await Share.shareXFiles(
      [
        XFile.fromData(
          utf8.encode(_encodeIcs(events, DateTime.now())),
          mimeType: 'text/calendar',
        ),
      ],
      fileNameOverrides: [_fileName],
      subject: '嬷嬷的小箱子-日历日程',
      sharePositionOrigin: sharePositionOrigin,
    );
  }

  /// Returns whether Android opened an editor. The calendar app owns saving.
  static Future<bool> openAndroidCalendar(CalendarSyncEvent event) async =>
      await _calendarChannel.invokeMethod<bool>('addEvent', {
        'title': event.title,
        'description': event.description,
        'beginTime': _allDayMillis(event.date),
        'endTime': _allDayMillis(event.endDate),
        if (event.recurrence != null) 'recurrence': event.recurrence,
      }) ??
      false;

  static int _allDayMillis(DateTime date) =>
      DateTime.utc(date.year, date.month, date.day).millisecondsSinceEpoch;

  static void _writeTextProperty(
    StringBuffer buffer,
    String property,
    String value,
  ) {
    buffer.writeln('$property:${_escapeText(value)}');
  }

  static String _escapeText(String value) {
    return value
        .replaceAll('\\', '\\\\')
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .replaceAll('\n', r'\n')
        .replaceAll(';', r'\;')
        .replaceAll(',', r'\,');
  }

  static String _formatDateOnly(DateTime date) {
    final y = date.year.toString().padLeft(4, '0');
    final m = date.month.toString().padLeft(2, '0');
    final d = date.day.toString().padLeft(2, '0');
    return '$y$m$d';
  }

  static String _formatUtc(DateTime date) {
    final y = date.year.toString().padLeft(4, '0');
    final m = date.month.toString().padLeft(2, '0');
    final d = date.day.toString().padLeft(2, '0');
    final h = date.hour.toString().padLeft(2, '0');
    final min = date.minute.toString().padLeft(2, '0');
    final s = date.second.toString().padLeft(2, '0');
    return '$y$m${d}T$h$min${s}Z';
  }
}
