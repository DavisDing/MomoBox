import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:momo_box/application/inventory_statistics_service.dart';
import 'package:momo_box/core/database/app_database.dart';
import 'package:momo_box/data/repositories/inventory_repository.dart';
import 'package:momo_box/data/repositories/settings_repository.dart';
import 'package:momo_box/data/repositories/sync_workspace_repository.dart';
import 'package:momo_box/domain/models/chore_models.dart';
import 'package:momo_box/domain/models/inventory_models.dart';
import 'package:momo_box/presentation/controllers/providers.dart';

void main() {
  late AppDatabase db;

  setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
  tearDown(() => db.close());

  for (final (now, start, end) in [
    // A 23-hour day in New York and a 25-hour day in the same zone.
    (
      DateTime.utc(2026, 3, 8, 17),
      DateTime.utc(2026, 3, 2, 5),
      DateTime.utc(2026, 3, 9, 4),
    ),
    (
      DateTime.utc(2026, 11, 1, 17),
      DateTime.utc(2026, 10, 26, 4),
      DateTime.utc(2026, 11, 2, 5),
    ),
  ]) {
    test('七天统计按家庭午夜划分，不多算次日或漏掉首日 $now', () async {
      final product = await InventoryRepository(db).createProductWithBatch(
        const IntakeDraft(name: '牛奶', category: '食品', quantity: 3),
      );
      await db.delete(db.stockMovements).go();
      for (final (id, instant, type, qty) in [
        ('before', start.subtract(const Duration(seconds: 1)), 'consume', -5),
        ('first', start, 'intake', 6),
        ('adjust', now, 'adjustment', 2),
        ('restocked', now, 'restock', 4),
        ('decrease', now, 'adjust', -1),
        ('exhausted', now, 'discard', 0),
        ('last', end.subtract(const Duration(seconds: 1)), 'consume', -3),
        ('next', end, 'discard', -7),
      ]) {
        await db
            .into(db.stockMovements)
            .insert(
              StockMovementsCompanion.insert(
                id: id,
                productId: product,
                type: type,
                quantity: qty,
                createdAt: instant,
              ),
            );
      }
      final service = InventoryStatisticsService(
        db,
        timeZone: 'America/New_York',
      );
      final value = await service.load(days: 7, now: now);
      expect(value.points, hasLength(7));
      expect(value.points.first.intake, 6);
      expect(value.points.last.intake, 7);
      expect(value.intake, 13);
      expect(value.consumed, 3);
      expect(value.products.single.consumed, 3);
      expect(value.discarded, 0);
      expect(value.points.last.date, DateTime(now.year, now.month, now.day));
    });
  }

  test('库存为空时家务、今日和统计仍使用绑定的家庭日期', () async {
    await SyncWorkspaceRepository(db).bind(
      const SyncWorkspaceIdentity(
        endpoint: 'https://nas.example',
        userId: 'user',
        familyId: 'home',
      ),
      isCurrent: () => true,
    );
    await SettingsRepository(db)
        .setValue('sync_family_time_zone:home', 'America/New_York');
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        calendarClockProvider.overrideWithValue(
          () => DateTime.utc(2027, 2, 1, 3),
        ),
        nasAppAccessProvider.overrideWithValue(NasAppAccess.connected),
      ],
    );
    addTearDown(container.dispose);
    final chores = container.read(choreServiceProvider);
    final added = await chores.addChore(
      title: '清洗',
      category: '家务',
      repeatInterval: ChoreRepeatInterval.monthly,
    );
    expect(added.nextDueDate, DateTime(2027, 2, 28));
    expect(container.read(familyTodayProvider), DateTime(2027, 1, 31));
    for (final days in [7, 30, 90]) {
      final stats = await container.read(
        inventoryStatisticsProvider(days).future,
      );
      expect(stats.points, hasLength(days));
      expect(stats.to, DateTime(2027, 1, 31));
      expect(stats.intake, 0);
    }
  });
}
