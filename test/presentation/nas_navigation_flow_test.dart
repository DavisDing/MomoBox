import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:momo_box/app/momo_box_app.dart';
import 'package:momo_box/application/network_status_source.dart';
import 'package:momo_box/core/database/app_database.dart';
import 'package:momo_box/data/repositories/settings_repository.dart';
import 'package:momo_box/presentation/controllers/providers.dart';
import 'package:momo_box/presentation/screens/alerts_screen.dart';
import 'package:momo_box/presentation/screens/assistant_screen.dart';
import 'package:momo_box/presentation/screens/home_screen.dart';
import 'package:momo_box/presentation/screens/inventory_screen.dart';
import 'package:momo_box/presentation/screens/settings_screen.dart';
import 'package:momo_box/presentation/screens/shopping_screen.dart';
import 'package:momo_box/presentation/screens/smart_home_screen.dart';
import 'package:momo_box/presentation/widgets/momo_components.dart';

class _IdleNetwork implements NetworkStatusSource {
  const _IdleNetwork();

  @override
  Stream<NetworkAvailability> get changes => const Stream.empty();

  @override
  Future<NetworkAvailability> get current async => NetworkAvailability.unknown;

  @override
  void dispose() {}
}

void main() {
  testWidgets('首次启动先显示 NAS 接入，接入后可访问五个主页面及今日快捷入口', (tester) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(database.close);
    await SettingsRepository(database).setValue(
      homeSectionOrderKey,
      'quick_intake,alert_summary,shopping_summary,chores_card,smart_home_quick',
    );
    // Drive the access states without relying on a deployed NAS or account.
    final access = StateProvider<NasAppAccess>((ref) => NasAppAccess.setup);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          nasAppAccessProvider.overrideWith((ref) => ref.watch(access)),
          syncNetworkStatusSourceProvider.overrideWithValue(
            const _IdleNetwork(),
          ),
        ],
        child: const MomoBoxApp(enableMediaReconciliation: false),
      ),
    );
    await _waitFor(tester, find.text('连接家庭 NAS'));
    expect(find.byType(HomeScreen), findsNothing);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(MomoBoxApp)),
    );
    container.read(access.notifier).state = NasAppAccess.connected;
    await _waitFor(tester, find.byType(HomeScreen));

    final alertsHeader =
        find
            .ancestor(
              of: find.text('最近需要关注'),
              matching: find.byWidgetPredicate((widget) => widget is Flex),
            )
            .first;
    final alerts = find.descendant(
      of: alertsHeader,
      matching: find.text('查看全部'),
    );
    await _waitFor(tester, alerts);
    await tester.ensureVisible(alerts);
    await tester.tap(alerts);
    await _waitFor(tester, find.byType(AlertsScreen));
    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();
    await _waitFor(tester, find.byType(HomeScreen));

    final shopping = find.descendant(
      of: find.widgetWithText(MomoCard, '暂无待采买物品。'),
      matching: find.widgetWithText(TextButton, '查看全部'),
    );
    await _waitFor(tester, shopping);
    await tester.ensureVisible(shopping);
    await tester.pumpAndSettle();
    await tester.tap(shopping);
    await _waitFor(tester, find.byType(ShoppingScreen));
    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();
    await _waitFor(tester, find.byType(HomeScreen));

    await _tapPrimaryNavigation(tester, '助手');
    await _waitFor(tester, find.byType(AssistantScreen));
    await _tapPrimaryNavigation(tester, '物品');
    await _waitFor(tester, find.byType(InventoryScreen));
    await _tapPrimaryNavigation(tester, '家居');
    await _waitFor(tester, find.byType(SmartHomeScreen));
    await _tapPrimaryNavigation(tester, '设置');
    await _waitFor(tester, find.byType(SettingsScreen));
    await _tapPrimaryNavigation(tester, '今日');
    await _waitFor(tester, find.byType(HomeScreen));

    expect(tester.takeException(), isNull);
    // Drift closes cancelled stream queries using a zero-duration timer.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });
}

Future<void> _tapPrimaryNavigation(WidgetTester tester, String label) async {
  final navigation = find.byWidgetPredicate(
    (widget) => widget is NavigationBar || widget is NavigationRail,
  );
  final target = find.descendant(of: navigation, matching: find.text(label));
  expect(target, findsOneWidget);
  await tester.tap(target);
  await tester.pump();
}

Future<void> _waitFor(WidgetTester tester, Finder finder) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump(const Duration(milliseconds: 50));
    if (finder.evaluate().isNotEmpty) return;
  }
  expect(finder, findsWidgets);
}
