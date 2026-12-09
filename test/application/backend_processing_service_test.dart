import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:drift/drift.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:momo_box/application/ai_fallback_executor.dart';
import 'package:momo_box/application/media_service.dart';
import 'package:momo_box/domain/models/recognition_models.dart';
import 'package:momo_box/application/backend_processing_service.dart';
import 'package:momo_box/core/database/app_database.dart';
import 'package:momo_box/data/nas/nas_api_error.dart';
import 'package:momo_box/data/nas/nas_sync_api.dart';
import 'package:momo_box/data/repositories/inventory_repository.dart';
import 'package:momo_box/data/repositories/media_repository.dart';
import 'package:momo_box/domain/models/inventory_models.dart';
import 'package:momo_box/services/media_storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('zero discard is accepted, invalid zero consume preserves page and cursor', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final inventory = InventoryRepository(db);
    final product = await inventory.createProductWithBatch(const IntakeDraft(name: '米', category: '食品生鲜', quantity: 1, lowStockThreshold: 1));
    final batch = (await db.select(db.productBatches).get()).single.id;
    var type = 'discard';
    final api = NasSyncApi('https://nas.example', accessToken: 'test', client: MockClient((_) async => http.Response(jsonEncode({
      'records': [{'id':'zero', 'cursor':1, 'product_id':product, 'batch_id':batch, 'operation_id':null,
        'type':type,'quantity':0,'created_at':'2026-11-03T01:00:00Z'}],
      'next_cursor':1, 'until':1, 'has_more':false,
    }), 200)));
    addTearDown(api.close);
    final service = BackendProcessingService(db, MediaRepository(db), MediaStorageService(), resolveApi: () async => api, scopeId: () => 'family');
    await service.syncHistory(api);
    expect((await db.select(db.stockMovements).get()).where((m) => m.id == 'zero').single.quantity, 0);
    await db.customStatement("DELETE FROM app_settings WHERE key LIKE 'sync_backend_history_cursor:%'");
    type = 'consume';
    await expectLater(service.syncHistory(api), throwsFormatException);
    expect(await db.customSelect("SELECT * FROM app_settings WHERE key LIKE 'sync_backend_history_cursor:%'").get(), isEmpty);
    expect((await inventory.loadInventory()).single.totalStock, 1);
  });

  test('history replaces only its correlated local event and never changes stock', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final inventory = InventoryRepository(db);
    final productId = await inventory.createProductWithBatch(const IntakeDraft(
      name: '米', category: '食品生鲜', quantity: 7, lowStockThreshold: 1));
    final local = (await inventory.loadMovements(productId)).single;
    final source = await db.customSelect('SELECT operation_id FROM stock_movement_sources').getSingle();
    final batch = await db.customSelect('SELECT batch_id FROM stock_movements WHERE id = ?', variables: [Variable.withString(local.id)]).getSingle();
    var current = true;
    final api = NasSyncApi('https://nas.example', accessToken: 'test',
      isSessionCurrent: () => current,
      client: MockClient((request) async => http.Response(jsonEncode({
        'records': [{
          'cursor': 1, 'id': 'server-record', 'product_id': productId,
          'batch_id': batch.read<String>('batch_id'), 'operation_id': source.read<String>('operation_id'),
          'type': 'restock', 'quantity': 7, 'note': 'server restock',
          'created_at': DateTime.now().toUtc().toIso8601String(),
        }], 'next_cursor': 1, 'until': 1, 'has_more': false,
      }), 200)));
    addTearDown(api.close);
    final service = BackendProcessingService(db, MediaRepository(db), MediaStorageService(),
      resolveApi: () async => api, scopeId: () => 'family');
    await service.syncHistory(api);
    expect((await inventory.loadMovements(productId)).single.id, 'server-record');
    expect((await inventory.loadMovements(productId)).single.type, local.type);
    expect((await inventory.loadInventory()).single.totalStock, 7);
    // Replayed immutable rows are upserted once, even after cursor recovery.
    await db.customStatement("DELETE FROM app_settings WHERE key LIKE 'sync_backend_history_cursor:%'");
    await service.syncHistory(api);
    expect(await inventory.loadMovements(productId), hasLength(1));
    current = false;
    await expectLater(service.syncHistory(api), throwsA(isA<NasApiError>()));
    expect((await inventory.loadInventory()).single.totalStock, 7);
  });

  test('malformed history page rolls back records and cursor', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final api = NasSyncApi('https://nas.example', accessToken: 'test',
      client: MockClient((_) async => http.Response(jsonEncode({
        'records': [], 'next_cursor': 0, 'until': 1, 'has_more': true,
      }), 200)));
    addTearDown(api.close);
    final service = BackendProcessingService(db, MediaRepository(db), MediaStorageService(),
      resolveApi: () async => api, scopeId: () => 'family');
    await expectLater(service.syncHistory(api), throwsFormatException);
    expect(await db.select(db.stockMovements).get(), isEmpty);
    expect(await db.select(db.appSettings).get(), isEmpty);
  });

  test('one missing local image does not prevent the next image from uploading', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory()); addTearDown(db.close);
    final dir = await Directory.systemTemp.createTemp('audit-media-'); addTearDown(() => dir.delete(recursive:true));
    final repository = MediaRepository(db);
    final missing = await repository.create(entityType:'product', entityId:'product', type:MediaAssetType.productImage,
      localPath:'${dir.path}/missing',mimeType:'image/jpeg',sizeBytes:3,sha256:'a');
    final file = await File('${dir.path}/present').writeAsBytes([1,2,3]);
    final valid = await repository.create(entityType:'product',entityId:'product',type:MediaAssetType.productImage,
      localPath:file.path,mimeType:'image/jpeg',sizeBytes:3,sha256:'b');
    final uploaded = <String>[];
    final api = NasSyncApi('https://nas.example',accessToken:'test',client:MockClient((r) async {
      if (r.url.path.endsWith('/upload')) { final id=(jsonDecode(r.body) as Map)['id'] as String; uploaded.add(id); return http.Response(jsonEncode({'id':id,'deleted_at':null}),200); }
      expect(r.url.path, endsWith('/media/changes'));
      return http.Response('{"assets":[],"next_cursor":0,"has_more":false}',200);
    }));addTearDown(api.close);
    final backend=BackendProcessingService(db,repository,MediaStorageService(),resolveApi:() async=>api,scopeId:()=> 'family');
    final media=MediaService(repository,MediaStorageService(),backend:backend);
    await expectLater(media.syncBackend(api),throwsStateError);
    expect(uploaded,[valid.id]);
    expect((await repository.loadAllActive()).firstWhere((a)=>a.id==missing.id).backendState,'failed');
  });

  test('product media resumes after a page limit and a transport failure', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final requests = <int>[];
    var interrupt = true;
    final api = NasSyncApi('https://nas.example', accessToken: 'test',
      client: MockClient((request) async {
        expect(request.url.path, endsWith('/media/changes'));
        final after = int.parse(request.url.queryParameters['after']!);
        requests.add(after);
        if (after == 1000 && interrupt) throw http.ClientException('connection dropped');
        if (after == 1050) return _mediaPage([], after);
        final next = after + 50;
        return _mediaPage(
          [for (var i = after + 1; i <= next; i++) _mediaRow(i, deleted: true)],
          next,
          more: next < 1050,
        );
      }));
    addTearDown(api.close);
    BackendProcessingService createService() => BackendProcessingService(
      db, MediaRepository(db), MediaStorageService(),
      resolveApi: () async => api, scopeId: () => 'family',
    );
    await expectLater(createService().refreshProducts(api), throwsStateError);
    await expectLater(createService().refreshProducts(api), throwsA(isA<NasApiError>()));
    interrupt = false;
    await createService().refreshProducts(api);
    await createService().refreshProducts(api);
    expect(requests, [for (var i = 0; i <= 20; i++) i * 50, 1000, 1050]);
    final settings = await db.select(db.appSettings).getSingle();
    expect(settings.value, '1050');
  });

  test('download failures are retried independently and do not undo later changes', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final directory = await Directory.systemTemp.createTemp('momo-media-sync-');
    addTearDown(() => directory.delete(recursive: true));
    final repository = MediaRepository(db);
    final failed = _mediaRow(1);
    final good = _mediaRow(2);
    final downloads = <String>[];
    var failFirst = true;
    var deleteSecond = false;
    final api = NasSyncApi('https://nas.example', accessToken: 'test',
      client: MockClient((request) async {
        final path = request.url.path;
        if (path.endsWith('/media/changes')) {
          final after = int.parse(request.url.queryParameters['after']!);
          if (after == 0) return _mediaPage([failed, good], 2);
          if (after == 2 && deleteSecond) {
            return _mediaPage([{...good, 'cursor': 3, 'deleted_at': '2026-12-09T00:00:00Z'}], 3);
          }
          if (after == 3) return _mediaPage([{...failed, 'cursor': 4}], 4);
          return _mediaPage([], after);
        }
        final id = request.url.pathSegments.last;
        downloads.add(id);
        if (id == failed['id'] && failFirst) return http.Response('{}', 503);
        final row = id == failed['id'] ? failed : good;
        return http.Response(jsonEncode({...row, 'content': 'AQID'}), 200);
      }));
    addTearDown(api.close);
    final backend = BackendProcessingService(db, repository, _SyncMediaStorage(directory),
      resolveApi: () async => api, scopeId: () => 'family');
    await expectLater(backend.refreshProducts(api), throwsStateError);
    final cached = (await repository.loadAllActive()).single;
    expect(cached.id, good['id']);
    expect((await db.select(db.appSettings).getSingle()).value, '2');
    expect(await File(cached.localPath).exists(), isTrue);

    failFirst = false;
    deleteSecond = true;
    await backend.refreshProducts(api);
    final originalOcrTime = DateTime(2026, 12, 7);
    await (db.update(db.mediaAssets)..where((asset) => asset.id.equals(failed['id'] as String)))
        .write(MediaAssetsCompanion(ocrUpdatedAt: Value(originalOcrTime)));
    await backend.refreshProducts(api);
    final remaining = (await repository.loadAllActive()).single;
    expect(remaining.id, failed['id']);
    expect(remaining.ocrText, 'sample');
    expect(remaining.ocrUpdatedAt, originalOcrTime);
    expect(await File(cached.localPath).exists(), isFalse);
    expect(downloads, [failed['id'], good['id'], failed['id']]);
  });

  test('backend AI uses NAS without any phone provider configuration or key', () async {
    final api = NasSyncApi('https://nas.example', accessToken: 'nas-token',
      client: MockClient((request) async {
        expect(request.url.host, 'nas.example');
        expect(request.headers['Authorization'], 'Bearer nas-token');
        if (request.url.path.endsWith('/capabilities')) {
          return http.Response('{"backend_ai":true}', 200);
        }
        final payload = jsonDecode(request.body) as Map;
        expect(payload['user_prompt'], 'OCR text');
        expect(payload.containsKey('api_key'), isFalse);
        expect(payload.containsKey('endpoint'), isFalse);
        return http.Response(jsonEncode({'content': 'draft', 'usage': {},
          'model': 'nas-model', 'protocol': 'chat', 'level': 'secondary', 'elapsed_ms': 5}), 200);
      }));
    addTearDown(api.close);
    final executor = AiFallbackExecutor(backendResolver: () async => api);
    addTearDown(executor.close);
    final result = await executor.execute( systemPrompt: 'contract', userPrompt: 'OCR text');
    expect(result.content, 'draft');
    expect(result.usedLevel, AiApiLevel.secondary);
  });

  test('lost upload receipt reuses original ID and OCR stays on backend', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final directory = await Directory.systemTemp.createTemp('momo-backend-media-');
    addTearDown(() => directory.delete(recursive: true));
    final file = await File('${directory.path}/source.jpg').writeAsBytes([1, 2, 3]);
    final repository = MediaRepository(db);
    final asset = await repository.create(entityType: 'product', entityId: 'product',
      type: MediaAssetType.instructionImage, localPath: file.path,
      mimeType: 'image/jpeg', sizeBytes: 3, sha256: 'source');
    final uploadBodies = <String>[];
    var ocrCalls = 0;
    final api = NasSyncApi('https://nas.example', accessToken: 'test', client: MockClient((request) async {
      if (request.url.path.endsWith('/upload')) {
        uploadBodies.add(request.body);
        if (uploadBodies.length == 1) throw http.ClientException('lost response');
        return http.Response(jsonEncode({'id': asset.id, 'deleted_at': null}), 200);
      }
      ocrCalls++;
      return http.Response(jsonEncode({'id': asset.id, 'ocr_status': 'complete', 'ocr_text': '后端文字'}), 200,
        headers: {'content-type': 'application/json; charset=utf-8'});
    }));
    addTearDown(api.close);
    final backend = BackendProcessingService(db, repository, MediaStorageService(),
      resolveApi: () async => api, scopeId: () => 'family');
    await expectLater(backend.upload(api, asset), throwsA(isA<NasApiError>()));
    expect(await file.exists(), isTrue);
    final state = await db.customSelect('SELECT state FROM backend_media_state').getSingle();
    expect(state.read<String>('state'), 'failed');
    final service = MediaService(repository, MediaStorageService(), backend: backend);
    expect(await service.runOcr(asset), '后端文字');
    expect(uploadBodies, hasLength(2));
    expect(uploadBodies[0], uploadBodies[1]);
    expect(ocrCalls, 1);
    expect((await repository.loadAllActive()).single.ocrText, '后端文字');
  });

  test('processing mode changed during response rejects late results', () async {
    var allowed = true;
    final api = NasSyncApi('https://nas.example', accessToken: 'test',
      client: MockClient((_) async { allowed = false; return http.Response('{"content":"late"}', 200); }));
    api.setProcessingGuard(() async { if (!allowed) throw StateError('mode changed'); });
    addTearDown(api.close);
    await expectLater(api.processingRequest('/ai/analyze', body: {}), throwsStateError);
  });

  test('processing mode changed during token refresh prevents upload retry', () async {
    var allowed = true;
    var requests = 0;
    final api = NasSyncApi('https://nas.example', accessToken: 'expired',
      refreshHandler: () async {
        allowed = false;
        return 'refreshed';
      },
      client: MockClient((_) async {
        requests++;
        return http.Response('{}', 401);
      }));
    api.setProcessingGuard(() async {
      if (!allowed) throw StateError('mode changed');
    });
    addTearDown(api.close);
    await expectLater(api.processingRequest('/media/upload', body: {}), throwsStateError);
    expect(requests, 1);
  });

  test('unavailable NAS never invokes any model endpoint', () async {
    final executor=AiFallbackExecutor(backendResolver:() async=>throw StateError('NAS offline'));
    await expectLater(executor.execute(systemPrompt:'contract',userPrompt:'text'),throwsStateError);
  });
}

Map<String, dynamic> _mediaRow(int cursor, {bool deleted = false}) => {
  'id': '10000000-0000-4000-8000-${cursor.toString().padLeft(12, '0')}',
  'cursor': cursor,
  'entity_type': 'product',
  'entity_id': '20000000-0000-4000-8000-000000000001',
  'media_type': 'product_image',
  'created_at': '2026-12-07T00:00:00Z',
  'deleted_at': deleted ? '2026-12-09T00:00:00Z' : null,
  'ocr_status': 'complete',
  'ocr_text': 'sample',
};

http.Response _mediaPage(List<Map<String, dynamic>> assets, int cursor, {bool more = false}) =>
    http.Response(jsonEncode({'assets': assets, 'next_cursor': cursor, 'has_more': more}), 200);

class _SyncMediaStorage extends MediaStorageService {
  _SyncMediaStorage(this.directory);

  final Directory directory;

  @override
  Future<StoredImageFile> storeBackendImage(String id, List<int> bytes) async {
    final file = await File('${directory.path}/$id.jpg').writeAsBytes(bytes);
    return StoredImageFile(path: file.path, mimeType: 'image/jpeg', sizeBytes: bytes.length, sha256: 'test');
  }
}
