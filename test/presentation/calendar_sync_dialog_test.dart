import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:momo_box/domain/models/chore_models.dart';
import 'package:momo_box/domain/models/inventory_models.dart';
import 'package:momo_box/presentation/controllers/providers.dart';
import 'package:momo_box/presentation/widgets/calendar_sync_dialog.dart';

void main() {
  testWidgets('系统日历缺少编辑器时保留 ICS 导出，传递同一天的全天周期事件', (tester) async {
    const channel = MethodChannel('com.example.momo_box/calendar');
    final calls = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return false;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final day = DateTime(2026, 12, 4);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          familyTimeZoneProvider.overrideWith(
            (ref) => Stream.value('America/New_York'),
          ),
          inventoryProvider.overrideWith(
            (ref) => Stream.value(<InventoryItem>[]),
          ),
          choresProvider.overrideWith(
            (ref) => Stream.value([
              ChoreItem(
                id: 'sheets',
                title: '换床单',
                category: '家务',
                repeatInterval: ChoreRepeatInterval.biweekly,
                nextDueDate: day,
              ),
            ]),
          ),
        ],
        child: const _CalendarHarness(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('打开提醒日历'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加到日历'));
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    await tester.tap(find.text('[周期家务] 换床单'));
    await tester.pumpAndSettle();

    expect(calls.single.method, 'addEvent');
    final payload = calls.single.arguments as Map;
    expect(payload['title'], '[周期家务] 换床单');
    expect(payload['description'], contains('周期家务：换床单'));
    expect(
      payload['beginTime'],
      DateTime.utc(2026, 12, 4).millisecondsSinceEpoch,
    );
    expect(
      payload['endTime'],
      DateTime.utc(2026, 12, 5).millisecondsSinceEpoch,
    );
    expect(payload['recurrence'], 'FREQ=WEEKLY;INTERVAL=2');
    expect(find.text('找不到可添加日程的日历应用。可保存或分享 ICS 文件。'), findsOneWidget);
    expect(find.text('分享 ICS'), findsOneWidget);

    final picker = _CalendarFilePicker();
    // The native singleton is not registered in this isolated widget test.
    FilePicker.platform = picker;
    await tester.tap(find.text('保存 ICS'));
    await tester.pumpAndSettle();
    expect(picker.fileName, 'momobox_reminders.ics');
    expect(picker.content, contains('X-WR-TIMEZONE:America/New_York\r\n'));
    expect(picker.content, contains('DTSTART;VALUE=DATE:20261204\r\n'));
    expect(picker.content, contains('RRULE:FREQ=WEEKLY;INTERVAL=2\r\n'));
    expect(picker.content, contains('TRIGGER:PT9H\r\n'));
    expect(find.text('已保存日历文件。'), findsOneWidget);
  });
}

class _CalendarFilePicker extends FilePicker {
  String? fileName;
  String? content;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    this.fileName = fileName;
    content = utf8.decode(bytes!);
    return '/test/$fileName';
  }
}

class _CalendarHarness extends ConsumerWidget {
  const _CalendarHarness();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(inventoryProvider);
    ref.watch(choresProvider);
    return MaterialApp(
      theme: ThemeData(platform: TargetPlatform.android),
      home: Scaffold(
        body: Builder(
          builder:
              (context) => TextButton(
                onPressed: () => CalendarSyncDialog.show(context),
                child: const Text('打开提醒日历'),
              ),
        ),
      ),
    );
  }
}
