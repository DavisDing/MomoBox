import 'dart:convert';

import '../inventory/expiry_rules.dart';

/// 周期循环模式
enum ChoreRepeatInterval {
  daily,
  weekly,
  biweekly,
  monthly,
  quarterly;

  DateTime nextAfter(DateTime date) => switch (this) {
    daily => ExpiryRules.addCalendarDays(date, 1),
    weekly => ExpiryRules.addCalendarDays(date, 7),
    biweekly => ExpiryRules.addCalendarDays(date, 14),
    monthly => ExpiryRules.addCalendarMonths(date, 1),
    quarterly => ExpiryRules.addCalendarMonths(date, 3),
  };
}

/// 周期家务/维护提醒模型
class ChoreItem {
  const ChoreItem({
    required this.id,
    required this.title,
    required this.category,
    required this.repeatInterval,
    required this.nextDueDate,
    this.customDays,
    this.lastCompletedDate,
    this.isEnabled = true,
    this.notes,
  });

  final String id;
  final String title;
  final String category; // 家居清洁, 耗材更换, 个人卫生, 设备维护
  final ChoreRepeatInterval repeatInterval;
  final int? customDays;
  final DateTime nextDueDate;
  final DateTime? lastCompletedDate;
  final bool isEnabled;
  final String? notes;

  /// 周期描述文字
  String get repeatDescription => switch (repeatInterval) {
        ChoreRepeatInterval.daily => '每天',
        ChoreRepeatInterval.weekly => '每周',
        ChoreRepeatInterval.biweekly => '每两周',
        ChoreRepeatInterval.monthly => '每月',
        ChoreRepeatInterval.quarterly => '每季度',
      };

  /// 是否今天待办或已逾期
  bool isDue({DateTime? today}) => isEnabled && daysUntil(today: today) <= 0;

  int daysUntil({DateTime? today}) =>
      ExpiryRules.daysUntil(nextDueDate, today: today)!;

  ChoreItem complete({DateTime? completionDate}) {
    final doneDate = ExpiryRules.dateOnly(completionDate ?? DateTime.now());
    return copyWith(
      lastCompletedDate: doneDate,
      nextDueDate: repeatInterval.nextAfter(doneDate),
    );
  }

  ChoreItem copyWith({
    String? id,
    String? title,
    String? category,
    ChoreRepeatInterval? repeatInterval,
    int? customDays,
    DateTime? nextDueDate,
    DateTime? lastCompletedDate,
    bool? isEnabled,
    String? notes,
  }) {
    return ChoreItem(
      id: id ?? this.id,
      title: title ?? this.title,
      category: category ?? this.category,
      repeatInterval: repeatInterval ?? this.repeatInterval,
      customDays: customDays ?? this.customDays,
      nextDueDate: nextDueDate ?? this.nextDueDate,
      lastCompletedDate: lastCompletedDate ?? this.lastCompletedDate,
      isEnabled: isEnabled ?? this.isEnabled,
      notes: notes ?? this.notes,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'category': category,
        'repeatInterval': repeatInterval.name,
        'customDays': customDays,
        'nextDueDate': nextDueDate.toIso8601String(),
        'lastCompletedDate': lastCompletedDate?.toIso8601String(),
        'isEnabled': isEnabled,
        'notes': notes,
      };

  factory ChoreItem.fromJson(Map<String, dynamic> json) {
    return ChoreItem(
      id: json['id'] as String,
      title: json['title'] as String,
      category: (json['category'] as String?) ?? '家居清洁',
      repeatInterval: ChoreRepeatInterval.values.firstWhere(
        (e) => e.name == json['repeatInterval'],
        orElse: () => ChoreRepeatInterval.weekly,
      ),
      customDays: json['customDays'] as int?,
      nextDueDate: DateTime.parse(json['nextDueDate'] as String),
      lastCompletedDate: json['lastCompletedDate'] != null
          ? DateTime.parse(json['lastCompletedDate'] as String)
          : null,
      isEnabled: (json['isEnabled'] as bool?) ?? true,
      notes: json['notes'] as String?,
    );
  }

  static List<ChoreItem> decodeList(String rawJson) {
    try {
      final list = jsonDecode(rawJson) as List<dynamic>;
      return list.map((item) => ChoreItem.fromJson(item as Map<String, dynamic>)).toList();
    } catch (_) {
      return [];
    }
  }

  static String encodeList(List<ChoreItem> items) {
    return jsonEncode(items.map((i) => i.toJson()).toList());
  }

  /// 常见家庭周期任务预设
  static List<ChoreItem> defaultPresets(DateTime baseDate) {
    final base = DateTime(baseDate.year, baseDate.month, baseDate.day);
    return [
      ChoreItem(
        id: 'chore-sheets',
        title: '更换床单被罩',
        category: '家居清洁',
        repeatInterval: ChoreRepeatInterval.biweekly,
        nextDueDate: ChoreRepeatInterval.biweekly.nextAfter(base),
        notes: '高温清洗杀菌并暴晒晾干',
      ),
      ChoreItem(
        id: 'chore-towels',
        title: '洗涤/消毒浴巾毛巾',
        category: '个人卫生',
        repeatInterval: ChoreRepeatInterval.weekly,
        nextDueDate: ChoreRepeatInterval.weekly.nextAfter(base),
        notes: '定期清洗防止滋生细菌',
      ),
      ChoreItem(
        id: 'chore-water-filter',
        title: '更换净水器/滤水壶滤芯',
        category: '耗材更换',
        repeatInterval: ChoreRepeatInterval.monthly,
        nextDueDate: ChoreRepeatInterval.monthly.nextAfter(base),
        notes: '保障家庭饮用水质健康',
      ),
    ];
  }
}
