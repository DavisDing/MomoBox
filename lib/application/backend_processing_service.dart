import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';

import '../core/database/app_database.dart';
import '../data/nas/nas_sync_api.dart';
import '../data/repositories/media_repository.dart';
import '../data/repositories/sync_workspace_repository.dart';
import '../domain/models/recognition_models.dart';
import '../services/media_storage_service.dart';

/// NAS processing is required. An unavailable session must throw.
typedef BackendResolver = Future<NasSyncApi?> Function();

class _MediaIdentityMismatch extends FormatException {
  const _MediaIdentityMismatch() : super('后端图片关联不匹配。');
}

class BackendProcessingService {
  static const _mediaPageSize = 50;
  static const _mediaPageBudget = 20;
  static const _mediaRetryLimit = 5;
  static const _metadataTimeout = Duration(seconds: 15);
  static final _uuidPattern = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  BackendProcessingService(this.database, this.repository, this.storage, {
    required this.resolveApi,
    required this.scopeId,
    this.mediaDownloadBudget = const Duration(seconds: 100),
  });
  final AppDatabase database;
  final MediaRepository repository;
  final MediaStorageService storage;
  final BackendResolver resolveApi;
  final String? Function() scopeId;
  final Duration mediaDownloadBudget;

  Future<void> _state(String id, String scope, String state, {String? error}) async {
    final changed = await database.customUpdate('''INSERT INTO backend_media_state
      (asset_id,scope_id,state,error,updated_at) VALUES (?,?,?,?,?)
      ON CONFLICT(asset_id) DO UPDATE SET state=excluded.state,
      error=excluded.error,updated_at=excluded.updated_at
      WHERE backend_media_state.scope_id=excluded.scope_id
        AND (backend_media_state.state IS NOT excluded.state OR
             backend_media_state.error IS NOT excluded.error)''',
      variables: [
        Variable.withString(id), Variable.withString(scope), Variable.withString(state),
        Variable<String>(error), Variable.withString(DateTime.now().toUtc().toIso8601String()),
      ]);
    if (changed != 0) database.notifyUpdates({TableUpdate.onTable(database.mediaAssets)});
  }

  Future<String> _scope(NasSyncApi api) async {
    await api.assertProcessingSession();
    final scope = scopeId();
    if (scope == null) throw StateError('请先登录当前家庭。');
    return scope;
  }

  /// Persist local intent against the original binding without requiring login.
  Future<void> stage(MediaAsset asset, {bool deleting = false}) async {
    final owner = await SyncWorkspaceRepository(database).readOwner();
    final current = scopeId();
    if (current != null && owner != null && current != owner.familyId) throw StateError('当前家庭与本机图片绑定不匹配。');
    final scope = owner?.familyId ?? current;
    if (scope == null) throw StateError('缺少原家庭绑定，请保留图片并重新登录。');
    final old = await database.customSelect('SELECT scope_id FROM backend_media_state WHERE asset_id=?',
      variables: [Variable.withString(asset.id)]).getSingleOrNull();
    if (old != null && old.read<String>('scope_id') != scope) throw StateError('图片家庭不匹配。');
    await _state(asset.id, scope, deleting ? 'deleting' : 'failed', error: '等待 NAS 会话恢复后同步');
  }

  // Commit both sides of the local delete before sending anything to the NAS.
  Future<MediaAsset?> stageDeletion(MediaAsset asset) => database.transaction(() async {
    await stage(asset, deleting: true);
    return repository.markDeleted(asset.id);
  });

  Future<void> flushDeletes(NasSyncApi api) async {
    final scope = await _scope(api);
    final rows = await database.customSelect("SELECT asset_id FROM backend_media_state WHERE scope_id=? AND state='deleting'",
      variables: [Variable.withString(scope)]).get();
    for (final row in rows) {
      final id = row.read<String>('asset_id');
      await api.processingRequest('/media/$id/delete');
      api.assertCurrentSession();
      final locals = await repository.loadActiveByIds([id]);
      await _deleteCachedMedia(api, id, scope, locals[id]);
    }
  }

  Future<void> upload(NasSyncApi api, MediaAsset asset) async {
    final scope = await _scope(api);
    await _upload(api, asset, scope);
  }

  Future<void> flushUploads(NasSyncApi api) async {
    final scope = await _scope(api);
    var failed = false;
    for (final asset in await repository.loadPendingUploads(scope)) {
      try {
        await _upload(api, asset, scope);
      } catch (_) {
        api.assertCurrentSession();
        failed = true;
      }
    }
    if (failed) throw StateError('部分图片尚未上传，请稍后重试。');
  }

  Future<String> _upload(NasSyncApi api, MediaAsset asset, String scope) async {
    api.assertCurrentSession();
    final state = await database.customSelect(
      'SELECT scope_id,state FROM backend_media_state WHERE asset_id=?',
      variables: [Variable.withString(asset.id)]).getSingleOrNull();
    if (state != null && state.read<String>('scope_id') != scope) {
      throw StateError('图片属于其他家庭，当前不支持改绑迁移。');
    }
    final status = state?.read<String>('state');
    if (status == 'deleted' || status == 'deleting') {
      throw StateError('图片已删除，不能上传或识别。');
    }
    final reassignment = await database.customSelect(
      'SELECT * FROM backend_media_reassign WHERE asset_id=?',
      variables: [Variable.withString(asset.id)]).getSingleOrNull();
    if (reassignment != null && reassignment.read<String>('scope_id') != scope) {
      throw StateError('图片关联属于其他家庭。');
    }
    if (status != null && const {'synced', 'ocr_processing', 'ocr_failed', 'ocr_complete', 'download_failed'}.contains(status)) {
      if (reassignment != null) await _finishReassign(api, asset.id, reassignment.read<String>('product_id'));
      return status;
    }
    await _state(asset.id, scope, 'uploading');
    try {
      final file = File(asset.localPath);
      if (!await file.exists()) throw StateError('图片文件已丢失，请重新拍摄。');
      if (await file.length() > 8 * 1024 * 1024) {
        throw StateError('图片超过 8 MiB，请选择较小的 JPEG 或 PNG 图片。');
      }
      final response = await api.processingRequest('/media/upload', body: {
        'id': asset.id, 'entity_type': reassignment == null ? asset.entityType : 'intake_draft',
        'entity_id': reassignment?.read<String>('from_entity_id') ?? asset.entityId, 'media_type': asset.type.storageValue,
        'content': base64Encode(await file.readAsBytes()),
        if (asset.hasOcrText) 'ocr_text': asset.ocrText,
      });
      api.assertCurrentSession();
      if (response['id'] != asset.id || response['deleted_at'] != null) {
        throw const FormatException('后端图片回执不匹配。');
      }
      await _state(asset.id, scope, 'synced');
    } catch (_) {
      // A lost response keeps the same UUID and bytes for safe retry.
      api.assertCurrentSession();
      await _state(asset.id, scope, 'failed', error: '上传未完成，请重试');
      rethrow;
    }
    if (reassignment != null) await _finishReassign(api, asset.id, reassignment.read<String>('product_id'));
    return 'synced';
  }

  Future<String> ocr(NasSyncApi api, MediaAsset asset) async {
    final scope = await _scope(api);
    // OCR receipts carry text only. Only a successful file restore or deletion
    // can settle an outstanding download, even if OCR is already complete.
    final pendingDownload = await _upload(api, asset, scope) == 'download_failed';
    Future<void> ocrState(String state, {String? error}) async {
      if (!pendingDownload) await _state(asset.id, scope, state, error: error);
    }
    await ocrState('ocr_processing');
    late Map<String, dynamic> result;
    try {
      result = await api.processingRequest('/media/${asset.id}/ocr');
    } catch (_) {
      api.assertCurrentSession();
      await ocrState('ocr_failed', error: '后端 OCR 未完成，可重试');
      rethrow;
    }
    api.assertCurrentSession();
    if (result['id'] != asset.id || result['deleted_at'] != null ||
        result['ocr_status'] != 'complete' || result['ocr_text'] is! String) {
      await ocrState('ocr_failed', error: '后端 OCR 失败，可重试或手动输入');
      throw StateError(result['ocr_status'] == 'processing'
          ? '后端正在识别，请稍后重试。' : '后端 OCR 失败，可重试或手动输入。');
    }
    final text = result['ocr_text'] as String;
    await database.transaction(() async {
      api.assertCurrentSession();
      await repository.updateOcr(asset.id, text);
      await ocrState('ocr_complete');
    });
    return text;
  }

  Future<void> delete(NasSyncApi api, MediaAsset asset) async {
    final scope = await _scope(api);
    // Always send the tombstone even after an unknown upload outcome.
    await api.processingRequest('/media/${asset.id}/delete');
    api.assertCurrentSession();
    await _state(asset.id, scope, 'deleted');
  }

  Future<void> _finishReassign(NasSyncApi api, String id, String productId) async {
    await api.processingRequest('/media/$id/reassign', body: {'product_id': productId});
    api.assertCurrentSession();
    await database.customStatement('DELETE FROM backend_media_reassign WHERE asset_id=?', [id]);
  }

  Future<void> reassignIntake(List<MediaAsset> assets, String productId) async {
    if (assets.isEmpty) return;
    NasSyncApi? selectedApi;
    try { selectedApi = await resolveApi(); } catch (_) { /* retain durable work for reconnect */ }
    final api = selectedApi;
    final owner = await SyncWorkspaceRepository(database).readOwner();
    final scope = api == null ? owner?.familyId : await _scope(api);
    if (scope == null) throw StateError('缺少原家庭绑定，无法迁移图片关联。');
    await database.transaction(() async {
      api?.assertCurrentSession();
      for (final asset in assets) {
        await database.customStatement('''INSERT OR IGNORE INTO backend_media_reassign
          (asset_id,scope_id,from_entity_id,product_id) VALUES (?,?,?,?)''',
          [asset.id, scope, asset.entityId, productId]);
      }
      await repository.reassignEntity(fromEntityType: 'intake_draft', fromEntityId: assets.first.entityId,
        toEntityType: 'product', toEntityId: productId);
    });
    if (api == null) throw StateError('图片已关联当前商品，后端待恢复登录后同步。');
    for (final asset in await repository.loadForEntity(entityType: 'product', entityId: productId)) {
      await upload(api, asset);
    }
  }

  Future<void> _deleteCachedMedia(
    NasSyncApi api, String id, String scope, MediaAsset? local,
  ) async {
    await database.transaction(() async {
      api.assertCurrentSession();
      if (local != null) await repository.markDeleted(id);
      await _state(id, scope, 'deleted');
    });
    // Reconciliation can remove an orphan after a crash. Never unlink a file
    // while a failed transaction could leave its metadata visible.
    if (local != null) {
      try {
        await storage.deleteIfExists(local.localPath);
      } on FileSystemException {
        // A cleanup failure must not turn a confirmed delete into a download.
      }
    }
  }

  /// Storage maintenance can repair unexpected loss of already synced files.
  Future<void> queueMissingProductFiles(Iterable<MediaAsset> assets) async {
    final owner = await SyncWorkspaceRepository(database).readOwner();
    if (owner == null) return;
    for (final asset in assets) {
      if (asset.entityType == 'product' &&
          const {'synced', 'ocr_processing', 'ocr_failed', 'ocr_complete'}.contains(asset.backendState) &&
          !await File(asset.localPath).exists()) {
        await _state(asset.id, owner.familyId, 'download_failed', error: '本机图片缺失，等待同步恢复');
      }
    }
  }

  Future<Map<String, dynamic>> _fetchMedia(NasSyncApi api, String id, Stopwatch timer) {
    final remaining = mediaDownloadBudget - timer.elapsed;
    if (remaining <= Duration.zero) throw StateError('本轮图片下载时间已用完。');
    return api.processingRequest('/media/$id', method: 'GET', timeout: remaining);
  }

  static final _sourceHash = RegExp(r'^[0-9a-f]{64}$');

  static bool _validProductMetadata(Map<String, dynamic> row) {
    final product = row['entity_id'];
    final deleted = row['deleted_at'];
    final created = row['created_at'];
    final hash = row['sha256'];
    final size = row['size_bytes'];
    return row['entity_type'] == 'product' &&
        product is String && _uuidPattern.hasMatch(product) &&
        MediaAssetType.values.any((type) => type.storageValue == row['media_type']) &&
        hash is String && _sourceHash.hasMatch(hash) &&
        size is int && size > 0 && size <= 8 * 1024 * 1024 &&
        created is String && DateTime.tryParse(created) != null &&
        (deleted == null || (deleted is String && DateTime.tryParse(deleted) != null));
  }

  Future<void> _applyProductMedia(
    NasSyncApi api, String scope, Map<String, dynamic> row, MediaAsset? local, Stopwatch timer, {
    bool includesContent = false,
  }) async {
    api.assertCurrentSession();
    final id = row['id'] as String;
    if (row['deleted_at'] != null) {
      await _deleteCachedMedia(api, id, scope, local);
      return;
    }

    StoredImageFile? downloaded;
    if (local == null || !await File(local.localPath).exists()) {
      final full = includesContent
          ? row
          : await _fetchMedia(api, id, timer);
      api.assertCurrentSession();
      if (full['id'] != id || !_validProductMetadata(full) ||
          full['entity_id'] != row['entity_id'] ||
          full['media_type'] != row['media_type'] || full['sha256'] != row['sha256'] ||
          full['size_bytes'] != row['size_bytes']) {
        throw const _MediaIdentityMismatch();
      }
      if (full['deleted_at'] != null) {
        await _deleteCachedMedia(api, id, scope, local);
        return;
      }
      row = full;
      // SHA-256 identifies the original upload. The NAS returns normalized JPEG bytes.
      final bytes = base64Decode(full['content'] as String);
      if (bytes.length != full['size_bytes']) {
        throw const FormatException('后端图片大小不符。');
      }
      downloaded = await storage.storeBackendImage(id, bytes);
    }
    final image = downloaded;
    final entityId = row['entity_id'] as String;
    final associationChanged = local != null && (local.entityType != 'product' || local.entityId != entityId);
    final state = switch (row['ocr_status']) {
      'pending' => 'synced',
      'processing' => 'ocr_processing',
      'failed' => 'ocr_failed',
      'complete' => 'ocr_complete',
      _ => throw const FormatException('后端图片识别状态无效。'),
    };
    final text = state == 'ocr_complete' ? (row['ocr_text'] as String).trim() : null;
    final changedText = text != null && (local?.ocrText ?? '') != text ? text : null;
    if (image == null && !associationChanged && changedText == null &&
        local != null && local.backendState == state && local.backendError == null) {
      return;
    }

    await database.transaction(() async {
      api.assertCurrentSession();
      if (image != null) {
        await repository.cacheRemote(id: id, entityType: 'product', entityId: entityId,
          type: MediaAssetType.fromStorageValue(row['media_type'] as String),
          localPath: image.path, mimeType: image.mimeType, sizeBytes: image.sizeBytes,
          sha256: image.sha256, createdAt: DateTime.parse(row['created_at'] as String));
      } else if (associationChanged) {
        await (database.update(database.mediaAssets)..where((asset) => asset.id.equals(id)))
            .write(MediaAssetsCompanion(entityType: const Value('product'), entityId: Value(entityId)));
      }
      if (changedText != null) await repository.updateOcr(id, changedText);
      await _state(id, scope, state);
    });
  }

  Future<bool> _retryMediaDownloads(NasSyncApi api, String scope, Stopwatch timer) async {
    final failed = await database.customSelect('''
      SELECT asset_id FROM backend_media_state
      WHERE scope_id=? AND state='download_failed'
      ORDER BY updated_at,asset_id LIMIT ?
    ''', variables: [Variable.withString(scope), Variable.withInt(_mediaRetryLimit + 1)]).get();
    if (failed.isEmpty) return false;
    final ids = failed.take(_mediaRetryLimit).map((row) => row.read<String>('asset_id')).toList();
    final locals = await repository.loadActiveByIds(ids);
    final blocked = await repository.loadBlockedSyncIds(scope, ids);
    var hasFailures = failed.length > ids.length;
    for (final id in ids) {
      api.assertCurrentSession();
      if (blocked.contains(id)) {
        await _state(id, scope, 'deleted');
        continue;
      }
      if (timer.elapsed >= mediaDownloadBudget) return true;
      try {
        final row = await _fetchMedia(api, id, timer);
        if (row['id'] != id || !_validProductMetadata(row)) {
          throw const FormatException('后端图片关联不匹配。');
        }
        await _applyProductMedia(api, scope, row, locals[id], timer, includesContent: true);
      } catch (_) {
        api.assertCurrentSession();
        hasFailures = true;
        // Retry other failures first on the next run if the queue exceeds one page.
        await database.customStatement('UPDATE backend_media_state SET updated_at=? WHERE asset_id=? AND scope_id=?',
          [DateTime.now().toUtc().toIso8601String(), id, scope]);
      }
    }
    return hasFailures;
  }

  Future<void> refreshProducts(NasSyncApi api) async {
    final scope = await _scope(api);
    final key = 'sync_product_media_cursor:$scope';
    final saved = await (database.select(database.appSettings)..where((row) => row.key.equals(key)))
        .getSingleOrNull();
    var after = int.tryParse(saved?.value ?? '') ?? 0;
    final timer = Stopwatch()..start();
    var hadFailures = await _retryMediaDownloads(api, scope, timer);
    for (var page = 0; page < _mediaPageBudget; page++) {
      final response = await api.processingRequest('/media/changes', method: 'GET',
        queryParameters: {'after': '$after'}, timeout: _metadataTimeout);
      final rows = (response['assets'] as List).cast<Map<String, dynamic>>();
      final next = response['next_cursor'] as int;
      final hasMore = response['has_more'] as bool;
      var previous = after;
      final ids = <String>{};
      for (final row in rows) {
        final cursor = row['cursor'] as int;
        final id = row['id'] as String;
        if (cursor <= previous || !ids.add(id) || !_uuidPattern.hasMatch(id) ||
            !_validProductMetadata(row)) {
          throw const FormatException('后端媒体分页无效。');
        }
        previous = cursor;
      }
      if (next != previous || rows.length > _mediaPageSize ||
          (hasMore && rows.length != _mediaPageSize)) {
        throw const FormatException('后端媒体分页无效。');
      }
      if (ids.isNotEmpty) {
        final batch = ids.toList();
        final locals = await repository.loadActiveByIds(batch);
        final blocked = await repository.loadBlockedSyncIds(scope, batch, tombstones: {
          for (final row in rows) if (row['deleted_at'] != null) row['id'] as String,
        });
        var identityMismatch = false;
        for (final row in rows) {
          api.assertCurrentSession();
          final id = row['id'] as String;
          if (blocked.contains(id)) continue;
          try {
            await _applyProductMedia(api, scope, row, locals[id], timer);
          } on _MediaIdentityMismatch {
            // Retry against the same metadata, never by ID alone.
            identityMismatch = true;
          } catch (_) {
            api.assertCurrentSession();
            hadFailures = true;
            await _state(id, scope, 'download_failed', error: '图片尚未恢复，其余图片继续同步');
          }
        }
        if (identityMismatch) throw const _MediaIdentityMismatch();
        // Each record was applied or staged for retry before advancing. On a
        // crash before this write, replaying the same page is safe.
        await api.assertProcessingSession();
        await database.customStatement('''
          INSERT INTO app_settings(key,value,updated_at) VALUES(?,?,?)
          ON CONFLICT(key) DO UPDATE SET value=excluded.value,updated_at=excluded.updated_at
        ''', [key, '$next', DateTime.now().millisecondsSinceEpoch ~/ 1000]);
        after = next;
      }
      if (!hasMore) {
        if (hadFailures) throw StateError('部分图片尚未恢复，请稍后重试。');
        return;
      }
      if (timer.elapsed >= mediaDownloadBudget) break;
    }
    throw StateError('图片同步尚未完成，下次从已保存的进度继续。');
  }

  Future<void> syncHistory(NasSyncApi api) async {
    final scope = await _scope(api);
    final key = 'sync_backend_history_cursor:$scope';
    final setting = await (database.select(database.appSettings)..where((v) => v.key.equals(key)))
        .getSingleOrNull();
    var after = int.tryParse(setting?.value ?? '') ?? 0;
    var until = 0;
    for (var page = 0; page < 100; page++) {
      final response = await api.processingRequest('/inventory/history', method: 'GET',
          queryParameters: {'after': '$after', 'until': '$until', 'limit': '100'});
      final records = (response['records'] as List).cast<Map<String, dynamic>>();
      final next = response['next_cursor'] as int;
      final high = response['until'] as int;
      final more = response['has_more'] as bool;
      if (high < after || (until != 0 && until != high) || next < after || next > high ||
          records.length > 100 || more != (next < high) ||
          (more && records.length != 100)) {
        throw const FormatException('操作历史分页无效。');
      }
      until = high;
      var previous = after;
      final ids = <String>{};
      final operations = <String>{};
      for (final row in records) {
        final cursor = row['cursor'] as int;
        final id = row['id'];
        final quantity = row['quantity'] as int;
        if (id is! String || id.isEmpty || !ids.add(id) ||
            cursor <= previous || cursor > next || (quantity == 0 && row['type'] != 'discard') ||
            (const {'consume', 'discard'}.contains(row['type']) && quantity > 0) ||
            (row['type'] == 'restock' && quantity < 0) ||
            !const {'consume', 'restock', 'discard', 'adjust'}.contains(row['type'])) {
          throw const FormatException('操作历史记录无效。');
        }
        final operation = row['operation_id'];
        if (operation is String && operation.isNotEmpty && !operations.add('$operation:${row['batch_id']}')) {
          throw const FormatException('操作历史包含重复操作/批次。');
        }
        previous = cursor;
      }
      if (previous != next) {
        throw const FormatException('操作历史游标与记录不符。');
      }
      api.assertCurrentSession();
      await database.transaction(() async {
        await api.assertProcessingSession();
        for (final row in records) {
          final product = await (database.select(database.products)..where((p) =>
              p.id.equals(row['product_id'] as String))).getSingleOrNull();
          final batch = await (database.select(database.productBatches)..where((b) =>
              b.id.equals(row['batch_id'] as String))).getSingleOrNull();
          // Inventory sync must land first; retain the page cursor on failure.
          if (product == null || batch == null || batch.productId != product.id) {
            throw StateError('请先完成库存同步，再恢复操作历史。');
          }
          final operationId = row['operation_id'] as String?;
          var source = operationId == null || operationId.isEmpty ? null : await database.customSelect(
            'SELECT local_id FROM stock_movement_sources WHERE operation_id=? AND batch_id=?',
            variables: [Variable.withString(row['operation_id'] as String? ?? ''),
              Variable.withString(batch.id)]).getSingleOrNull();
          if (source == null && row['operation_id'] is String) {
            final oldOutbox = await (database.select(database.syncOutbox)..where((o) =>
                o.scopeId.equals(scope) & o.operationId.equals(row['operation_id'] as String))).get();
            if (oldOutbox.length == 1) {
              final request = jsonDecode(oldOutbox.single.requestJson) as Map;
              final instant = DateTime.tryParse(request['client_updated_at'] as String? ?? '');
              if (instant != null) {
                final matches = await (database.select(database.stockMovements)..where((m) =>
                  m.batchId.equals(batch.id) & m.quantity.equals(row['quantity'] as int) &
                  m.createdAt.equals(instant))).get();
                if (matches.length == 1) {
                  await database.customStatement(
                    'INSERT OR IGNORE INTO stock_movement_sources(operation_id,batch_id,local_id) VALUES (?,?,?)',
                    [row['operation_id'], batch.id, matches.single.id]);
                  source = await database.customSelect(
                    'SELECT local_id FROM stock_movement_sources WHERE operation_id=? AND batch_id=?',
                    variables: [Variable.withString(row['operation_id'] as String), Variable.withString(batch.id)]).getSingleOrNull();
                }
              }
            }
          }
          StockMovementRecord? original = await (database.select(database.stockMovements)..where((m) =>
            m.id.equals(row['id'] as String))).getSingleOrNull();
          if (source != null) {
            final sourceId = source.read<String>('local_id');
            original ??= await (database.select(database.stockMovements)..where((m) =>
              m.id.equals(sourceId))).getSingleOrNull();
            await (database.delete(database.stockMovements)..where((m) => m.id.equals(sourceId))).go();
          }
          await database.into(database.stockMovements).insertOnConflictUpdate(
            StockMovementsCompanion.insert(id: row['id'] as String,
              productId: product.id, batchId: Value(batch.id),
              type: original?.type ?? (row['type'] == 'restock' || row['type'] == 'adjust' ? 'adjustment' : row['type'] as String),
              quantity: row['quantity'] as int, note: Value(original?.note ?? switch (row['type']) {
                'consume' => '消耗', 'restock' => '补充库存', 'discard' => '批次报废', _ => '库存调整',
              }),
              createdAt: DateTime.parse(row['created_at'] as String)));
          if (operationId != null && operationId.isNotEmpty) {
            await database.customStatement('''INSERT INTO stock_movement_sources(operation_id,batch_id,local_id) VALUES (?,?,?)
              ON CONFLICT(operation_id,batch_id) DO UPDATE SET local_id=excluded.local_id''',
              [operationId, batch.id, row['id']]);
          }
        }
        await api.assertProcessingSession();
        await database.into(database.appSettings).insertOnConflictUpdate(
          AppSettingsCompanion.insert(key: key, value: '$next', updatedAt: DateTime.now()));
      });
      after = next;
      if (!more) return;
    }
    throw StateError('历史较多，稍后同步将继续恢复。');
  }
}
