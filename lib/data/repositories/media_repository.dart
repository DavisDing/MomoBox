import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/database/app_database.dart';
import '../../domain/models/recognition_models.dart';

class MediaRepository {
  MediaRepository(this._database, {Uuid? uuid}) : _uuid = uuid ?? const Uuid();

  final AppDatabase _database;
  final Uuid _uuid;

  Stream<List<MediaAsset>> watchForEntity({
    required String entityType,
    required String entityId,
  }) =>
      (_database.select(_database.mediaAssets)
            ..where((asset) => asset.entityType.equals(entityType))
            ..where((asset) => asset.entityId.equals(entityId))
            ..where((asset) => asset.deletedAt.isNull())
            ..orderBy([(asset) => OrderingTerm.desc(asset.createdAt)]))
          .watch()
          .asyncMap(_toModels);

  Future<List<MediaAsset>> loadForEntity({
    required String entityType,
    required String entityId,
  }) =>
      (_database.select(_database.mediaAssets)
            ..where((asset) => asset.entityType.equals(entityType))
            ..where((asset) => asset.entityId.equals(entityId))
            ..where((asset) => asset.deletedAt.isNull())
            ..orderBy([(asset) => OrderingTerm.desc(asset.createdAt)]))
          .get()
          .then(_toModels);

  Future<List<MediaAsset>> loadAllActive() =>
      (_database.select(_database.mediaAssets)..where((asset) => asset.deletedAt.isNull()))
          .get()
          .then(_toModels);

  Future<Map<String, MediaAsset>> loadActiveByIds(List<String> ids) async {
    final records = await (_database.select(_database.mediaAssets)
          ..where((asset) => asset.id.isIn(ids) & asset.deletedAt.isNull()))
        .get();
    return {for (final asset in await _toModels(records)) asset.id: asset};
  }

  Future<List<MediaAsset>> loadPendingUploads(String scope) async {
    final rows = await _database.customSelect('''
      SELECT a.* FROM media_assets a
      LEFT JOIN backend_media_state s ON s.asset_id=a.id
      WHERE a.deleted_at IS NULL AND (
        s.asset_id IS NULL OR (
          s.scope_id=? AND s.state NOT IN ('deleting','deleted') AND (
            s.state IN ('failed','uploading') OR EXISTS (
              SELECT 1 FROM backend_media_reassign r
              WHERE r.asset_id=a.id AND r.scope_id=s.scope_id
            )
          )
        )
      )
    ''', variables: [Variable.withString(scope)]).get();
    return [for (final row in rows) _toModel(_database.mediaAssets.map(row.data))];
  }

  Future<Set<String>> loadBlockedSyncIds(String scope, List<String> ids, {
    Set<String> tombstones = const {},
  }) async {
    final placeholders = List.filled(ids.length, '?').join(',');
    final rows = await _database.customSelect('''
      SELECT asset_id, scope_id<>? AS other_scope FROM backend_media_state
      WHERE asset_id IN ($placeholders) AND (scope_id<>? OR state IN ('deleting','deleted'))
      UNION ALL
      SELECT id, 0 FROM media_assets WHERE id IN ($placeholders) AND deleted_at IS NOT NULL
    ''', variables: [
      Variable.withString(scope),
      ...ids.map(Variable.withString), Variable.withString(scope),
      ...ids.map(Variable.withString),
    ]).get();
    // Local deletion blocks live images. A matching NAS tombstone must still
    // finish local cleanup, but it can never cross a household boundary.
    return {
      for (final row in rows)
        if (row.read<int>('other_scope') != 0 || !tombstones.contains(row.read<String>('asset_id')))
          row.read<String>('asset_id'),
    };
  }

  Future<MediaAsset> create({
    required String entityType,
    required String entityId,
    required MediaAssetType type,
    required String localPath,
    required String mimeType,
    required int sizeBytes,
    required String sha256,
    int? width,
    int? height,
  }) async {
    final now = DateTime.now();
    final id = _uuid.v4();
    await _database.into(_database.mediaAssets).insert(
          MediaAssetsCompanion.insert(
            id: id,
            entityType: entityType,
            entityId: entityId,
            mediaType: type.storageValue,
            localPath: localPath,
            mimeType: mimeType,
            sizeBytes: sizeBytes,
            width: Value(width),
            height: Value(height),
            sha256: sha256,
            createdAt: now,
          ),
        );
    return MediaAsset(
      id: id,
      entityType: entityType,
      entityId: entityId,
      type: type,
      localPath: localPath,
      mimeType: mimeType,
      sizeBytes: sizeBytes,
      sha256: sha256,
      width: width,
      height: height,
      createdAt: now,
    );
  }

  Future<void> cacheRemote({required String id, required String entityType,
    required String entityId, required MediaAssetType type,
    required String localPath, required String mimeType, required int sizeBytes,
    required String sha256, required DateTime createdAt}) async {
    final existing = await (_database.select(_database.mediaAssets)..where((m) => m.id.equals(id)))
      .getSingleOrNull();
    // A locally pending delete must not be resurrected by a stale remote page.
    if (existing?.deletedAt != null) return;
    await _database.into(_database.mediaAssets).insertOnConflictUpdate(
      MediaAssetsCompanion.insert(id: id, entityType: entityType, entityId: entityId,
        mediaType: type.storageValue, localPath: localPath, mimeType: mimeType,
        sizeBytes: sizeBytes, sha256: sha256, createdAt: createdAt));
  }

  Future<void> updateOcr(String id, String text) async {
    final normalized = text.trim();
    await (_database.update(_database.mediaAssets)
          ..where((asset) => asset.id.equals(id)))
        .write(
          MediaAssetsCompanion(
            ocrText: Value(normalized.isEmpty ? null : normalized),
            ocrUpdatedAt: Value(DateTime.now()),
          ),
        );
  }

  Future<void> reassignEntity({
    required String fromEntityType,
    required String fromEntityId,
    required String toEntityType,
    required String toEntityId,
  }) async {
    await (_database.update(_database.mediaAssets)
          ..where((asset) => asset.entityType.equals(fromEntityType))
          ..where((asset) => asset.entityId.equals(fromEntityId))
          ..where((asset) => asset.deletedAt.isNull()))
        .write(
          MediaAssetsCompanion(
            entityType: Value(toEntityType),
            entityId: Value(toEntityId),
          ),
        );
  }

  Future<MediaAsset?> markDeleted(String id) async {
    final record = await (_database.select(_database.mediaAssets)
          ..where((asset) => asset.id.equals(id))
          ..where((asset) => asset.deletedAt.isNull()))
        .getSingleOrNull();
    if (record == null) return null;
    await (_database.update(_database.mediaAssets)
          ..where((asset) => asset.id.equals(id)))
        .write(MediaAssetsCompanion(deletedAt: Value(DateTime.now())));
    return _toModel(record);
  }

  Future<List<MediaAsset>> _toModels(List<MediaAssetRecord> records) async {
    if (records.isEmpty) return [];
    final states = <String, QueryRow>{};
    // Stay below SQLite's parameter limit for larger photo libraries.
    for (var offset = 0; offset < records.length; offset += 400) {
      final ids = records.skip(offset).take(400).map((r) => r.id).toList();
      final rows = await _database.customSelect(
        'SELECT asset_id,state,error FROM backend_media_state WHERE asset_id IN (${List.filled(ids.length, '?').join(',')})',
        variables: ids.map(Variable.withString).toList()).get();
      for (final row in rows) { states[row.read<String>('asset_id')] = row; }
    }
    return [for (final record in records) _toModel(record,
      backendState: states[record.id]?.read<String>('state'),
      backendError: states[record.id]?.readNullable<String>('error'))];
  }

  MediaAsset _toModel(MediaAssetRecord record, {String? backendState, String? backendError}) => MediaAsset(
        backendState: backendState, backendError: backendError,
        id: record.id,
        entityType: record.entityType,
        entityId: record.entityId,
        type: MediaAssetType.fromStorageValue(record.mediaType),
        localPath: record.localPath,
        mimeType: record.mimeType,
        sizeBytes: record.sizeBytes,
        width: record.width,
        height: record.height,
        sha256: record.sha256,
        ocrText: record.ocrText,
        ocrUpdatedAt: record.ocrUpdatedAt,
        createdAt: record.createdAt,
      );
}
