import 'package:momo_box/presentation/screens/home_screen.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:momo_box/app/momo_box_app.dart';
import 'package:momo_box/app/momo_theme.dart';
import 'package:momo_box/application/barcode_lookup_service.dart';
import 'package:momo_box/application/inventory_service.dart';
import 'package:momo_box/application/shopping_service.dart';
import 'package:momo_box/core/database/app_database.dart';
import 'package:momo_box/data/repositories/inventory_repository.dart';
import 'package:momo_box/data/repositories/shopping_repository.dart';
import 'package:momo_box/data/repositories/settings_repository.dart';
import 'package:momo_box/domain/models/chore_models.dart';
import 'package:momo_box/domain/models/inventory_models.dart';
import 'package:momo_box/domain/inventory/inventory_sorting.dart';
import 'package:momo_box/presentation/controllers/providers.dart';
import 'package:momo_box/presentation/screens/alerts_screen.dart';
import 'package:momo_box/presentation/screens/product_detail_screen.dart';
import 'package:momo_box/presentation/screens/shopping_screen.dart';
import 'package:momo_box/presentation/screens/inventory_screen.dart';
import 'package:momo_box/presentation/screens/settings_screen.dart';
import 'package:momo_box/presentation/widgets/intake_sheet.dart';
import 'package:momo_box/presentation/screens/assistant_screen.dart';
import 'package:momo_box/presentation/widgets/momo_floating_dock.dart';

void main() {
  late AppDatabase database;

  setUp(() {
    database = AppDatabase.forTesting(NativeDatabase.memory());
  });

  tearDown(() => database.close());

  testWidgets('今日先过滤已暂停家务，再按最近到期取三项', (tester) async {
    final settings = SettingsRepository(database);
    await settings.setValue(homeSectionOrderKey, 'chores_card');
    await settings.setValue('recurring_chores_list', ChoreItem.encodeList([
      for (final i in [0, 4, 3, 2, 1])
        ChoreItem(id: '$i', title: '任务$i', category: '家居清洁',
          repeatInterval: ChoreRepeatInterval.monthly, isEnabled: i != 0,
          nextDueDate: DateTime(2027, 1, i + 1)),
    ]));
    await _pumpApp(tester, database);
    await _pumpUntilFound(tester, find.text('任务1'));
    expect(find.text('任务0'), findsNothing);
    expect(find.text('任务4'), findsNothing);
    expect(tester.getTopLeft(find.text('任务1')).dy, lessThan(tester.getTopLeft(find.text('任务2')).dy));
    expect(tester.getTopLeft(find.text('任务2')).dy, lessThan(tester.getTopLeft(find.text('任务3')).dy));
    await _disposeWidgetTree(tester);
  });

  testWidgets('今日保留单一入库入口并移除重复服务和提醒汇总', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await SettingsRepository(database).setValue(homeSectionOrderKey, 'quick_intake');
    await _pumpApp(tester, database);
    await _pumpUntilFound(tester, find.text('记录新物品'));
    expect(find.text('记录新物品'), findsOneWidget);
    expect(find.text('扫码入库'), findsNothing);
    expect(find.text('拍照识别'), findsNothing);
    expect(find.text('手动录入'), findsNothing);
    final homeScroll = find.descendant(
      of: find.byType(HomeScreen),
      matching: find.byType(Scrollable),
    ).first;
    final scroll = tester.state<ScrollableState>(homeScroll).position;
    scroll.jumpTo(scroll.maxScrollExtent);
    await _pumpForUi(tester);
    expect(find.text('服务状态'), findsNothing);
    expect(find.text('提醒汇总'), findsNothing);
    expect(find.text('NAS服务'), findsNothing);
    expect(find.text('HA服务'), findsNothing);
    expect(find.text('AI服务'), findsNothing);
    final intakeEntry = find.text('记录新物品');
    await tester.scrollUntilVisible(intakeEntry, -160, scrollable: homeScroll);
    await _pumpForUi(tester);
    expect(intakeEntry.hitTestable(), findsOneWidget);
    await tester.tap(intakeEntry);
    await _pumpUntilFound(tester, find.byType(IntakeSheet));
    expect(tester.takeException(), isNull);
    await _disposeWidgetTree(tester);
  });

  testWidgets('今日位于中央且为默认首页，助手有独立路由', (tester) async {
    await _pumpApp(tester, database);
    await _pumpUntilFound(tester, find.byType(NavigationBar));
    final central = find
        .descendant(
          of: find.byType(NavigationBar),
          matching: find.byType(NavigationDestination),
        )
        .at(2);
    expect(tester.getSemantics(central).label, contains('今日'));
    expect(tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,2);
    final assistant=find.descendant(of:find.byType(NavigationBar),matching:find.byType(NavigationDestination)).at(0);
    await tester.tap(assistant);
    await _pumpUntilFound(tester,find.byType(AssistantScreen));
    expect(find.byTooltip('关闭助手'), findsNothing);
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.byType(IntakeSheet),findsNothing);
    expect(tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,0);
    final container=ProviderScope.containerOf(tester.element(find.byType(MomoBoxApp)));
    expect(container.read(appRouterProvider).routeInformationProvider.value.uri.path,'/assistant');
    await tester.tap(central);
    await _pumpUntilFound(tester,find.byType(HomeScreen));
    expect(container.read(appRouterProvider).routeInformationProvider.value.uri.path,'/');
    await _disposeWidgetTree(tester);
  });

  testWidgets('我的末项避让Dock，二级页隐藏Dock且返回保留位置', (tester) async {
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    tester.view.padding = const FakeViewPadding(bottom: 34);
    tester.view.viewPadding = const FakeViewPadding(bottom: 34);
    await SettingsRepository(database).setValue('font_scale', '1.3');
    await _pumpApp(tester, database);
    await _pumpUntilFound(tester, find.byType(NavigationBar));
    await tester.tap(
      find.descendant(
        of: find.byType(NavigationBar),
        matching: find.text('设置'),
      ),
    );
    await _pumpUntilFound(tester, find.byType(SettingsScreen));
    await _pumpForUi(tester);
    final last = find.text('数据与隐私');
    final settingsScroll = find.descendant(
      of: find.byType(SettingsScreen),
      matching: find.byType(Scrollable),
    ).first;
    await tester.scrollUntilVisible(last, 240, scrollable: settingsScroll);
    final scrollable = tester.state<ScrollableState>(
      settingsScroll,
    );
    scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
    await tester.pump();
    final tile = find.ancestor(of: last, matching: find.byType(ListTile)).first;
    expect(
      tester.getBottomLeft(tile).dy,
      lessThan(tester.getTopLeft(find.byType(MomoFloatingCapsuleDock)).dy),
    );
    final previousOffset = scrollable.position.pixels;
    await tester.tap(last);
    await _pumpUntilFound(tester, find.byType(SettingsCategoryScreen));
    await _pumpForUi(tester);
    expect(find.byType(MomoFloatingCapsuleDock), findsNothing);
    final categoryScroll = find.descendant(of: find.byType(SettingsCategoryScreen), matching: find.byType(Scrollable)).first;
    final about = find.text('关于应用');
    await tester.scrollUntilVisible(about, 240, scrollable: categoryScroll);
    await _pumpForUi(tester);
    await tester.tap(about);
    await _pumpUntilFound(tester, find.byType(AboutSettingsScreen));
    await _pumpForUi(tester);
    expect(
      MomoDockInsets.bottomOf(tester.element(find.byType(AboutSettingsScreen))),
      0,
    );
    expect(find.byType(MomoFloatingCapsuleDock), findsNothing);
    expect(find.byType(BackButton).hitTestable(), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await _pumpForUi(tester);
    expect(find.byType(SettingsCategoryScreen), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await _pumpForUi(tester);
    expect(find.byType(SettingsScreen), findsOneWidget);
    expect(find.byType(MomoFloatingCapsuleDock), findsOneWidget);
    expect(tester.state<ScrollableState>(settingsScroll).position.pixels,
      closeTo(previousOffset, 0.01));
    expect(tester.takeException(), isNull);
    await _disposeWidgetTree(tester);
  });

  testWidgets('首页家居预览不伪报场景或设备执行成功', (tester) async {
    await SettingsRepository(database).setValue(homeSectionOrderKey, 'smart_home_quick');
    await _pumpApp(tester, database);
    await _pumpUntilFound(tester, find.text('家居 · 未接入'));
    final container = ProviderScope.containerOf(tester.element(find.byType(MomoBoxApp)));
    final state = container.read(smartHomeControllerProvider);
    // The NAS-backed controller must not populate the preview with mock data.
    expect(state.devices, isEmpty);
    expect(state.nasOnline, isFalse);
    expect(find.byType(Switch), findsNothing);
    expect(find.textContaining('已向 Home Assistant 发送执行指令'), findsNothing);
    expect(find.textContaining('执行指令已下发'), findsNothing);
    await _disposeWidgetTree(tester);
  });

  testWidgets('相似商品可以合并、新建或取消并保留表单', (tester) async {
    final inventory = InventoryService(InventoryRepository(database));
    await inventory.intake(const IntakeDraft(
      name: '原商品',
      category: '食品生鲜',
      quantity: 2,
      barcode: '6900000000001',
    ));

    await _pumpSheet(tester, database);
    await _pumpUntilFound(tester, _field('物品名称 *'));
    await _enterField(tester, '物品名称 *', '待确认商品');
    await _enterField(tester, '条码', '6900000000001');
    await _submitSheet(tester);
    expect(find.text('发现相似商品'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await _pumpUntilAbsent(tester, find.text('发现相似商品'));
    await _scrollSheetToTop(tester);
    await _pumpUntilFound(tester, _field('物品名称 *'));
    expect(find.text('发现相似商品'), findsNothing);
    expect(_fieldController(tester, '物品名称 *').text, '待确认商品');
    await _scrollSheetUntilFound(tester, _field('条码'));
    expect(_fieldController(tester, '条码').text, '6900000000001');
    expect(await database.select(database.products).get(), hasLength(1));

    await _submitSheet(tester);
    await tester.tap(find.text('合并到已有商品'));
    await _pumpForUi(tester);
    expect(await database.select(database.products).get(), hasLength(1));
    expect(await database.select(database.productBatches).get(), hasLength(2));

    await _pumpUntilAbsent(tester, _field('物品名称 *'));
    await _openIntakeSheet(tester);
    await _enterField(tester, '物品名称 *', '独立商品');
    await _enterField(tester, '条码', '6900000000001');
    await _submitSheet(tester);
    await tester.tap(find.text('新建独立商品'));
    await _pumpForUi(tester);
    expect(await database.select(database.products).get(), hasLength(2));
    expect(await database.select(database.productBatches).get(), hasLength(3));
    await _pumpUntilAbsent(tester, _field('物品名称 *'));
    await _disposeWidgetTree(tester);
  });

  testWidgets('采购多选与右侧编辑入库互不干扰', (tester) async {
    final shopping = ShoppingService(ShoppingRepository(database));
    await shopping.addOrMerge(
      itemName: '洗衣液',
      targetQuantity: 3,
      reason: '已用完',
      category: '其他物品',
    );
    await shopping.addOrMerge(
      itemName: '肥皂', targetQuantity: 1, reason: '补货', category: '家居清洁',
    );

    await _pumpScreen(tester, database, const ShoppingScreen());
    await _pumpUntilFound(tester, find.text('洗衣液'));
    final laundryCard = find.ancestor(of: find.text('洗衣液'), matching: find.byType(Card));
    await tester.tap(find.descendant(of: laundryCard, matching: find.byType(Checkbox)));
    await _pumpForUi(tester);
    expect(find.text('入库（1）'), findsOneWidget);
    expect(_field('物品名称 *'), findsNothing);
    expect((await database.select(database.shoppingEntries).get()).every((entry) => !entry.isCompleted), isTrue);
    await tester.tap(find.text('全选'));
    await _pumpForUi(tester);
    expect(find.text('取消全选'), findsOneWidget);
    await tester.tap(find.text('取消全选'));
    await _pumpForUi(tester);
    expect(find.text('入库（1）'), findsNothing);

    await tester.tap(find.descendant(of: laundryCard, matching: find.byTooltip('编辑入库')));
    await _pumpUntilFound(tester, _field('物品名称 *'));
    expect(_fieldController(tester, '物品名称 *').text, '洗衣液');
    expect(_fieldController(tester, '入库数量 *').text, '3');
    await _dismissModalRoute(tester);
    await _disposeWidgetTree(tester);
  });

  testWidgets('单项编辑按关联 ID 补入同名商品，保留另一商品库存', (tester) async {
    final repository = InventoryRepository(database);
    const draft = IntakeDraft(name: '牛奶', category: '食品生鲜', quantity: 2);
    final first = await repository.createProductWithBatch(draft);
    final second = await repository.createProductWithBatch(draft);
    await ShoppingRepository(database).addOrMerge(
      itemName: '旧名称', productId: second, category: '食品生鲜',
      targetQuantity: 3, reason: '补货',
    );
    await _pumpScreen(tester, database, const ShoppingScreen());
    await _pumpUntilFound(tester, find.byTooltip('编辑入库'));
    await tester.tap(find.byTooltip('编辑入库'));
    await _pumpUntilFound(tester, _field('物品名称 *'));
    expect(_fieldController(tester, '物品名称 *').text, '牛奶');
    expect(tester.widget<TextField>(_field('物品名称 *')).readOnly, isTrue);
    expect(_fieldController(tester, '入库数量 *').text, '3');
    await _submitSheet(tester);
    await _pumpUntilAbsent(tester, find.byType(IntakeSheet));
    final items = await repository.loadInventory();
    expect({for (final item in items) item.id: item.totalStock}, {first: 2, second: 5});
    expect(await ShoppingRepository(database).readEntries(), isEmpty);
    await _disposeWidgetTree(tester);
  });

  testWidgets('关联失效时取消编辑保留采购和库存记录', (tester) async {
    final repository = InventoryRepository(database);
    final id = await repository.createProductWithBatch(
      const IntakeDraft(name: '牛奶', category: '食品生鲜', quantity: 2),
    );
    final shopping = ShoppingRepository(database);
    await shopping.addOrMerge(
      itemName: '牛奶', productId: id, category: '食品生鲜',
      targetQuantity: 3, reason: '补货',
    );
    await repository.applyRemoteProductDelete(
      productId: id, version: 1, deletedAt: DateTime.utc(2027),
    );
    await _pumpScreen(tester, database, const ShoppingScreen());
    await _pumpUntilFound(tester, find.byTooltip('编辑入库'));
    await tester.tap(find.byTooltip('编辑入库'));
    await _pumpUntilFound(tester, find.text('关联商品已不存在'));
    await tester.tap(find.text('取消'));
    await _pumpForUi(tester);
    expect(find.byType(IntakeSheet), findsNothing);
    expect((await shopping.readEntries()).single.productId, id);
    expect(await database.select(database.productBatches).get(), hasLength(1));
    await _disposeWidgetTree(tester);
  });

  testWidgets('采购批量选择时同名同资料候选按 ID 区分', (tester) async {
    final repository = InventoryRepository(database);
    const draft = IntakeDraft(
      name: '纸巾', category: '纸品湿巾', quantity: 2, location: '储物间',
    );
    final first = await repository.createProductWithBatch(draft);
    final second = await repository.createProductWithBatch(draft);
    await ShoppingRepository(database).addOrMerge(
      itemName: '纸巾', category: '纸品湿巾', targetQuantity: 3, reason: '补货',
    );
    await _pumpScreen(tester, database, const ShoppingScreen());
    await _pumpUntilFound(tester, find.byType(Checkbox));
    await tester.tap(find.byType(Checkbox));
    await _pumpForUi(tester);
    await tester.tap(find.text('入库（1）'));
    await _pumpUntilFound(tester, find.textContaining('储物间 · 物品 ID $first'));
    await tester.tap(find.textContaining('储物间 · 物品 ID $second'));
    await _pumpUntilFound(tester, find.text('确认批量入库'));
    await tester.tap(find.text('确认入库'));
    await _pumpUntilAbsent(tester, find.text('纸巾'));
    final items = await repository.loadInventory();
    expect({for (final item in items) item.id: item.totalStock}, {first: 2, second: 5});
    await _disposeWidgetTree(tester);
  });

  testWidgets('已关联采购项批量入库新增批次并保留原库存', (tester) async {
    final inventory = InventoryService(InventoryRepository(database));
    final productId = await inventory.intake(const IntakeDraft(
      name: '牛奶', category: '食品生鲜', quantity: 2,
    ));
    await ShoppingService(ShoppingRepository(database)).addOrMerge(
      itemName: '牛奶', targetQuantity: 3, reason: '补货',
      productId: productId, category: '食品生鲜',
    );
    await _pumpScreen(tester, database, const ShoppingScreen());
    await _pumpUntilFound(tester, find.text('牛奶'));
    await tester.tap(find.byType(Checkbox));
    await _pumpForUi(tester);
    await tester.tap(find.text('入库（1）'));
    await _pumpUntilFound(tester, find.text('确认批量入库'));
    await tester.tap(find.text('确认入库'));
    await _pumpForUi(tester);
    await _pumpUntilAbsent(tester, find.text('牛奶'));
    final items = await InventoryRepository(database).loadInventory();
    expect(items.single.id, productId);
    expect(items.single.totalStock, 5);
    expect(items.single.batches, hasLength(2));
    // Sync deletion preserves a tombstone, but removes the item from the list.
    expect(
      await tester.runAsync(() => ShoppingRepository(database).watchEntries().first),
      isEmpty,
    );
    final deletedEntry = await database.select(database.shoppingEntries).getSingle();
    expect(deletedEntry.deletedAt, isNotNull);
    expect(deletedEntry.productId, productId);
    expect(deletedEntry.targetQuantity, 3);
    await _disposeWidgetTree(tester);
  });

  testWidgets('未关联采购项遇相似商品须确认，取消不写入库存', (tester) async {
    final inventory = InventoryService(InventoryRepository(database));
    await inventory.intake(const IntakeDraft(
      name: '纸巾', category: '纸品湿巾', quantity: 2,
    ));
    await ShoppingService(ShoppingRepository(database)).addOrMerge(
      itemName: '纸巾', targetQuantity: 3, reason: '补货', category: '纸品湿巾',
    );
    await _pumpScreen(tester, database, const ShoppingScreen());
    await _pumpUntilFound(tester, find.text('纸巾'));
    await tester.tap(find.byType(Checkbox));
    await _pumpForUi(tester);
    await tester.tap(find.text('入库（1）'));
    await _pumpUntilFound(tester, find.text('「纸巾」可能已在库存中'));
    await tester.tap(find.text('取消本次入库'));
    await _pumpForUi(tester);
    expect((await InventoryRepository(database).loadInventory()).single.totalStock, 2);
    expect(await database.select(database.shoppingEntries).get(), hasLength(1));
    await _disposeWidgetTree(tester);
  });

  testWidgets('采买清单可按类别筛选', (tester) async {
    final shopping = ShoppingService(ShoppingRepository(database));
    await shopping.addOrMerge(itemName: '苹果', targetQuantity: 1, reason: '购买', category: '食品生鲜');
    await shopping.addOrMerge(itemName: '电池', targetQuantity: 1, reason: '购买', category: '电池灯具');
    await _pumpScreen(tester, database, const ShoppingScreen());
    await _pumpUntilFound(tester, find.text('苹果'));
    await tester.tap(find.text('全部类别'));
    await _pumpForUi(tester);
    await tester.tap(find.text('食品生鲜').last);
    await _pumpForUi(tester);
    expect(find.text('苹果'), findsOneWidget);
    expect(find.text('电池'), findsNothing);
    await _disposeWidgetTree(tester);
  });

  testWidgets('库存总览点击后显示异常商品并可退出', (tester) async {
    final inventory = InventoryService(InventoryRepository(database));
    await inventory.intake(IntakeDraft(
      name: '临期商品', category: '食品生鲜', quantity: 2,
      expiryDate: DateTime.now().add(const Duration(days: 1)),
    ));
    await inventory.intake(const IntakeDraft(
      name: '正常商品', category: '食品生鲜', quantity: 2,
    ));
    await _pumpScreen(tester, database, const InventoryScreen());
    await _pumpUntilFound(tester, find.text('正常商品'));
    expect(find.text('临期商品'), findsOneWidget);
    expect(find.text('低库存'), findsNothing);
    await tester.tap(find.byTooltip('查看异常物品'));
    await _pumpForUi(tester);
    expect(find.text('临期商品'), findsOneWidget);
    expect(find.text('正常商品'), findsNothing);
    await tester.tap(find.byTooltip('查看全部物品'));
    await _pumpForUi(tester);
    expect(find.text('正常商品'), findsOneWidget);
    await _disposeWidgetTree(tester);
  });

  testWidgets('主题变更应用新配色且保持固定导航标签', (tester) async {
    await _pumpApp(tester, database);
    await _pumpUntilFound(tester, find.byType(NavigationBar));
    final settingsRepo = SettingsRepository(database);
    for (final palette in MomoPalette.allPalettes) {
      await settingsRepo.setValue('theme', palette.storedValue);
      await _pumpForUi(tester);
      final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
      expect(app.theme!.colorScheme.primary, palette.primary);
      expect(app.darkTheme!.colorScheme.primary,
          palette.skin == MomoSkin.defaultSkin ? const Color(0xFFBECDA8) : Color.lerp(palette.primary, Colors.white, 0.35));
      final destinations = tester.widgetList<NavigationDestination>(
        find.descendant(
          of: find.byType(NavigationBar),
          matching: find.byType(NavigationDestination),
        ),
      );
      expect(destinations.map((destination) => destination.label),
          ['助手', '物品', '今日', '家居', '设置']);
    }
    await _disposeWidgetTree(tester);
  });

testWidgets('提醒支持单条和分组已处理，确认状态持久化', (tester) async {
    final inventory = InventoryService(InventoryRepository(database));
    final today = _today();
    await inventory.intake(IntakeDraft(
      name: '过期物品',
      category: '其他物品',
      quantity: 2,
      expiryDate: today.subtract(const Duration(days: 1)),
    ));
    await inventory.intake(IntakeDraft(
      name: '临期物品',
      category: '其他物品',
      quantity: 2,
      expiryDate: today.add(const Duration(days: 2)),
    ));
    await inventory.intake(IntakeDraft(
      name: '低库存物品',
      category: '其他物品',
      quantity: 1,
      lowStockThreshold: 3,
    ));

    await _pumpScreen(tester, database, const AlertsScreen());
    await _pumpUntilFound(tester, find.text('过期物品'));
    expect(find.text('过期物品'), findsOneWidget);
    expect(find.text('临期物品'), findsOneWidget);

    await tester.tap(find.byTooltip('标记已处理').first);
    await _pumpForUi(tester);
    expect(find.text('过期物品'), findsNothing);
    expect((await database.select(database.reminderAcknowledgments).get()), hasLength(1));

    await tester.tap(find.text('全部标记已处理').first);
    await _pumpForUi(tester);
    expect(find.text('临期物品'), findsNothing);
    expect((await database.select(database.reminderAcknowledgments).get()), hasLength(2));
    await _scrollUntilFound(tester, find.text('低库存物品'));
    expect(find.text('低库存物品'), findsOneWidget);
    await _disposeWidgetTree(tester);
  });

  testWidgets('低库存提醒在恢复阈值后确认失效，再次跌破时重新出现', (tester) async {
    final inventory = InventoryService(InventoryRepository(database));
    final productId = await inventory.intake(const IntakeDraft(
      name: '周期性低库存',
      category: '其他物品',
      quantity: 1,
      lowStockThreshold: 2,
    ));
    final batchId = (await database.select(database.productBatches).get()).single.id;

    await _pumpApp(tester, database);
    await _pumpUntilFound(tester, find.descendant(of: find.byType(HomeScreen), matching: find.text('查看全部')).first);
    await tester.tap(find.descendant(of: find.byType(HomeScreen), matching: find.text('查看全部')).first);
    final alertItem = find.descendant(
      of: find.byType(AlertsScreen),
      matching: find.text('周期性低库存'),
    );
    await _pumpUntilFound(tester, alertItem);
    expect(alertItem, findsOneWidget);

    await tester.tap(find.byTooltip('标记已处理'));
    await _pumpForUi(tester);
    expect(alertItem, findsNothing);

    await inventory.replenishBatch(batchId, 2);
    await _pumpForUi(tester);
    await inventory.consumeBatch(productId, batchId, 2);
    await _pumpUntilFound(tester, alertItem);
    expect(alertItem, findsOneWidget);
    await _disposeWidgetTree(tester);
  });

  testWidgets('商品详情支持补充、指定批次消耗和报废二次确认', (tester) async {
    final inventory = InventoryService(InventoryRepository(database));
    final today = _today();
    final productId = await inventory.intake(IntakeDraft(
      name: '多批次商品',
      category: '食品生鲜',
      quantity: 3,
      batchNo: '近批次',
      expiryDate: today.add(const Duration(days: 5)),
    ));
    await inventory.intake(
      IntakeDraft(
        name: '多批次商品',
        category: '食品生鲜',
        quantity: 4,
        batchNo: '远批次',
        expiryDate: today.add(const Duration(days: 20)),
      ),
      mergeProductId: productId,
    );

    await _pumpScreen(tester, database, ProductDetailScreen(productId: productId));
    await _scrollUntilFound(tester, find.text('近批次'));
    expect(find.text('近批次'), findsOneWidget);
    await _scrollUntilFound(tester, find.text('远批次'));
    expect(find.text('远批次'), findsOneWidget);

    await _tapBatchMenu(tester, '近批次');
    await _pumpForUi(tester);
    await tester.tap(find.text('消耗指定数量'));
    await _pumpForUi(tester);
    await tester.enterText(find.byType(TextField), '2');
    await tester.tap(find.text('确认消耗'));
    await _pumpForUi(tester);

    var batches = await database.select(database.productBatches).get();
    final nearBatch = batches.singleWhere((batch) => batch.batchNo == '近批次');
    expect(nearBatch.remainingQuantity, 1);

    await _tapBatchMenu(tester, '远批次');
    await _pumpForUi(tester);
    await tester.tap(find.text('补充指定数量'));
    await _pumpForUi(tester);
    await tester.enterText(find.byType(TextField), '2');
    await tester.tap(find.text('确认补充'));
    await _pumpForUi(tester);

    batches = await database.select(database.productBatches).get();
    final farBatch = batches.singleWhere((batch) => batch.batchNo == '远批次');
    expect(farBatch.remainingQuantity, 6);

    await _tapBatchMenu(tester, '远批次');
    await _pumpForUi(tester);
    await tester.tap(find.text('报废批次'));
    await _pumpForUi(tester);
    expect(find.text('确认报废批次？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await _pumpForUi(tester);
    expect((await database.select(database.productBatches).get()).singleWhere((batch) => batch.batchNo == '远批次').isDiscarded, isFalse);

    await _tapBatchMenu(tester, '远批次');
    await _pumpForUi(tester);
    await tester.tap(find.text('报废批次'));
    await _pumpForUi(tester);
    await tester.tap(find.text('确认报废'));
    await _pumpForUi(tester);
    expect((await database.select(database.productBatches).get()).singleWhere((batch) => batch.batchNo == '远批次').isDiscarded, isTrue);
    await _disposeWidgetTree(tester);
  });

  testWidgets('条码配置损坏时提示重新配置且不静默覆盖存储', (tester) async {
    final settings = SettingsRepository(database);
    const raw = '{broken';
    await settings.setValue(BarcodeLookupService.profilesKey, raw);
    await _pumpScreen(tester, database, const BarcodeSettingsScreen());
    await _pumpUntilFound(tester, find.text('条码接口配置格式无效，请重新配置。'));
    expect(await settings.getValue(BarcodeLookupService.profilesKey), raw);
    expect(find.text('添加配置'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _disposeWidgetTree(tester);
  });

  testWidgets('窄屏、横屏和键盘打开时关键页面仍可操作', (tester) async {
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    await _pumpApp(tester, database);
    await _pumpUntilFound(tester, find.byType(NavigationBar));
    expect(find.byType(NavigationBar), findsOneWidget);
    // Check immediately so a narrow-screen overflow is attributed to the
    // screen that caused it instead of a later keyboard interaction.
    expect(tester.takeException(), isNull);

    // 访问首页提醒详情
    await _pumpUntilFound(tester, find.descendant(of: find.byType(HomeScreen), matching: find.text('查看全部')).first);
    await tester.tap(find.descendant(of: find.byType(HomeScreen), matching: find.text('查看全部')).first);
    await _pumpUntilFound(tester, find.text('效期与库存提醒'));
    expect(find.text('效期与库存提醒'), findsOneWidget);
    tester.binding.handlePopRoute();
    await _pumpUntilAbsent(tester, find.text('效期与库存提醒'));
    await _pumpForUi(tester);

    // 切换到底栏“库存”Tab
    await tester.tap(find.descendant(
      of: find.byType(NavigationBar),
      matching: find.text('物品'),
    ));
    await _pumpUntilFound(tester, find.byType(InventoryScreen));
    await _pumpUntilFound(tester, find.byTooltip('入库'));
    expect(tester.takeException(), isNull);
    expect(find.byType(TextField).hitTestable(), findsOneWidget);
    expect(find.byType(PopupMenuButton<InventorySortOption>).hitTestable(), findsOneWidget);
    final sortButton = find.byType(PopupMenuButton<InventorySortOption>);
    await tester.tap(sortButton);
    await _pumpForUi(tester);
    for (final entry in find.byType(PopupMenuItem<InventorySortOption>).evaluate()) {
      final rect = tester.getRect(find.byWidget(entry.widget));
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(320));
    }
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('库存从多到少'));
    await _pumpForUi(tester);
    expect(tester.takeException(), isNull);


    await tester.tap(find.byTooltip('入库'));
    await tester.pump();
    final nameField = _field('物品名称 *');
    await _pumpUntilFound(tester, nameField);
    await tester.showKeyboard(nameField);
    tester.view.viewInsets = const FakeViewPadding(bottom: 280);
    await tester.pump();
    final sheetScrollView = find.descendant(
      of: find.byType(DraggableScrollableSheet).first,
      matching: find.byType(Scrollable),
    ).first;
    final submitButton = find.text('确认入库');
    for (var attempt = 0; attempt < 8 && submitButton.evaluate().isEmpty; attempt++) {
      await tester.drag(sheetScrollView, const Offset(0, -240), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(submitButton, findsOneWidget);
    expect(tester.takeException(), isNull);

    tester.view.viewInsets = const FakeViewPadding();
    tester.view.physicalSize = const Size(800, 480);
    await tester.pump();
    expect(find.text('确认入库'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _dismissModalRoute(tester);
    await _disposeWidgetTree(tester);
  });
}

// Several screens intentionally show indeterminate loading indicators while
// repository streams connect. Avoid pumpAndSettle, which waits forever for
// those animations; bounded frames still allow routes and async UI work to render.
Future<void> _pumpForUi(WidgetTester tester) async {
  // Riverpod streams and modal route transitions can require more than one
  // frame on the GitHub Actions runner. Keep this bounded instead of using
  // pumpAndSettle because some screens intentionally show indeterminate
  // progress indicators.
  await tester.pump();
  for (var index = 0; index < 4; index++) {
    await tester.pump(const Duration(milliseconds: 150));
  }
}

Future<void> _pumpUntilFound(
  WidgetTester tester,
  Finder finder, {
  Duration step = const Duration(milliseconds: 100),
  int maxPumps = 30,
}) async {
  for (var attempt = 0; attempt < maxPumps; attempt++) {
    if (finder.evaluate().isNotEmpty) return;
    await tester.pump(step);
  }

  if (finder.evaluate().isEmpty) {
    throw TestFailure(
      'Timed out after ${step.inMilliseconds * maxPumps} ms waiting for ${finder.describeMatch(Plurality.many)}.',
    );
  }
}

Future<void> _scrollUntilFound(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    240,
    scrollable: find.byType(Scrollable).first,
  );
}

Future<void> _pumpUntilAbsent(
  WidgetTester tester,
  Finder finder, {
  Duration step = const Duration(milliseconds: 100),
  int maxPumps = 30,
}) async {
  for (var attempt = 0; attempt < maxPumps; attempt++) {
    if (finder.evaluate().isEmpty) return;
    await tester.pump(step);
  }

  throw TestFailure(
    'Timed out after ${step.inMilliseconds * maxPumps} ms waiting for ${finder.describeMatch(Plurality.many)} to disappear.',
  );
}

Future<void> _pumpSheet(WidgetTester tester, AppDatabase database) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
          nasAppAccessProvider.overrideWithValue(NasAppAccess.connected),
          databaseProvider.overrideWithValue(database)],
      child: MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () => showModalBottomSheet<void>(
                  context: context,
                  isScrollControlled: true,
                  useSafeArea: true,
                  builder: (_) => const IntakeSheet(),
                ),
                child: const Text('打开测试入库表单'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await _openIntakeSheet(tester);
}

Future<void> _openIntakeSheet(WidgetTester tester) async {
  await tester.tap(find.text('打开测试入库表单'));
  await _pumpUntilFound(tester, _field('物品名称 *'));
}

Future<void> _scrollSheetToTop(WidgetTester tester) async {
  final sheetScrollView = find.descendant(
    of: find.byType(DraggableScrollableSheet),
    matching: find.byType(Scrollable),
  ).first;
  final scrollable = tester.state<ScrollableState>(sheetScrollView);
  scrollable.position.jumpTo(scrollable.position.minScrollExtent);
  await tester.pump();
}

Future<void> _scrollSheetUntilFound(WidgetTester tester, Finder finder) async {
  final sheetScrollView = find.descendant(
    of: find.byType(DraggableScrollableSheet),
    matching: find.byType(Scrollable),
  ).first;
  await tester.scrollUntilVisible(
    finder,
    120,
    scrollable: sheetScrollView,
  );
}

Future<void> _dismissModalRoute(WidgetTester tester) async {
  tester.binding.handlePopRoute();
  await _pumpUntilAbsent(tester, _field('物品名称 *'));
}

Future<void> _disposeWidgetTree(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  // Drift defers closing stream queries with a zero-duration timer.
  await tester.pump(const Duration(milliseconds: 1));
}

Future<void> _pumpScreen(WidgetTester tester, AppDatabase database, Widget child) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
          nasAppAccessProvider.overrideWithValue(NasAppAccess.connected),
          databaseProvider.overrideWithValue(database)],
      child: MaterialApp(home: Scaffold(body: child)),
    ),
  );
  await _pumpForUi(tester);
}

Future<void> _pumpApp(WidgetTester tester, AppDatabase database) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
          nasAppAccessProvider.overrideWithValue(NasAppAccess.connected),
          databaseProvider.overrideWithValue(database)],
      child: const MomoBoxApp(enableMediaReconciliation: false),
    ),
  );
  await _pumpForUi(tester);
}

Future<void> _tapBatchMenu(WidgetTester tester, String batchNo) async {
  final batchLabel = find.text(batchNo);
  await _scrollUntilFound(tester, batchLabel);
  final batchCard = find.ancestor(
    of: batchLabel,
    matching: find.byType(Card),
  ).first;
  final menu = find.descendant(
    of: batchCard,
    matching: find.byTooltip('批次操作'),
  );
  await tester.ensureVisible(menu);
  await tester.pump();
  await tester.tap(menu);
  await _pumpForUi(tester);
}

Future<void> _enterField(WidgetTester tester, String label, String value) async {
  final field = _field(label);
  await tester.ensureVisible(field);
  await tester.enterText(field, value);
}

Future<void> _submitSheet(WidgetTester tester) async {
  final submitButton = find.widgetWithText(FilledButton, '确认入库');
  final sheetScrollView = find.descendant(
    of: find.byType(DraggableScrollableSheet),
    matching: find.byType(Scrollable),
  ).first;
  for (var attempt = 0; attempt < 8 && submitButton.evaluate().isEmpty; attempt++) {
    await tester.drag(sheetScrollView, const Offset(0, -240), warnIfMissed: false);
    await tester.pump(const Duration(milliseconds: 100));
  }
  // DraggableScrollableSheet can retain text-field focus outside the test
  // viewport. This helper exercises the form callback once the actual button
  // is mounted; the responsive flow below covers pointer-driven scrolling.
  tester.widget<FilledButton>(submitButton).onPressed!();
  await _pumpForUi(tester);
}

Finder _field(String label) => find.byWidgetPredicate(
      (widget) => widget is TextField && widget.decoration?.labelText == label,
      description: 'TextField($label)',
    );

TextEditingController _fieldController(WidgetTester tester, String label) =>
    tester.widget<TextField>(_field(label)).controller!;

DateTime _today() {
  final now = DateTime.now();
  return DateTime(now.year, now.month, now.day);
}
