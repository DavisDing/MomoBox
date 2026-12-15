import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../domain/models/nas_sync_models.dart';
import '../../domain/models/nas_import_models.dart';
import 'nas_api_error.dart';
import 'nas_endpoint.dart';

typedef NasSyncAccessTokenProvider = String? Function();
typedef NasSyncTokenRefresh = Future<String?> Function();

/// HTTP boundary for the NAS sync contract.
///
/// This class deliberately does not depend on [NasApiClient]'s private
/// transport state. Callers may provide a token provider (the normal seam),
/// or set a token directly for tests/temporary wiring. No scheduling or
/// persistence is performed here.
class NasSyncApi {
  NasSyncApi(
    String baseUrl, {
    String? accessToken,
    NasSyncAccessTokenProvider? accessTokenProvider,
    NasSyncTokenRefresh? refreshHandler,
    bool Function()? isSessionCurrent,
    http.Client? client,
    Duration requestTimeout = const Duration(seconds: 15),
  })  : _client = client ?? http.Client(),
        _requestTimeout = requestTimeout,
        _baseUri = nasApiBaseUri(baseUrl),
        _accessToken = accessToken,
        _accessTokenProvider = accessTokenProvider,
        _refreshHandler = refreshHandler,
        _isSessionCurrent = isSessionCurrent;

  final http.Client _client;
  final Duration _requestTimeout;
  final Uri _baseUri;
  final NasSyncAccessTokenProvider? _accessTokenProvider;
  final bool Function()? _isSessionCurrent;
  String? _accessToken;
  NasSyncTokenRefresh? _refreshHandler;
  Future<String?>? _refreshInFlight;
  int _sessionRevision = 0;
  bool _closed = false;
  Future<void> Function()? _processingGuard;

  void setProcessingGuard(Future<void> Function() guard) => _processingGuard = guard;
  Future<void> assertProcessingSession() async {
    assertCurrentSession();
    await _processingGuard?.call();
    assertCurrentSession();
  }

  bool matchesEndpoint(String endpoint) {
    try {
      return _baseUri == nasApiBaseUri(endpoint);
    } on NasApiError {
      return false;
    }
  }

  /// Also guard database-only work after a network response has been parsed.
  void assertCurrentSession() => _requireCurrentSession(_sessionRevision);

  void setAccessToken(String? token) {
    if (_closed) return;
    final normalized = token?.trim();
    _accessToken = normalized == null || normalized.isEmpty ? null : normalized;
    if (_accessToken == null) {
      _sessionRevision++;
      _refreshInFlight = null;
    }
  }

  void setRefreshHandler(NasSyncTokenRefresh? handler) {
    if (_closed) return;
    _refreshHandler = handler;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _sessionRevision++;
    _accessToken = null;
    _refreshHandler = null;
    _refreshInFlight = null;
    _client.close();
  }

  /// Reads wire-contract versions without creating or rotating a checkpoint.
  Future<NasSyncVersions> capabilities() async {
    final json = await _sendJson(method: 'GET', path: '/capabilities');
    return _parse(json, NasSyncVersions.fromJson);
  }

  Future<NasImportCapabilities> importCapabilities({required String deviceId}) async {
    final json = await _sendJson(method: 'GET', path: '/sync/import/capabilities',
      queryParameters: {'device_id': deviceId});
    return _parse(json, NasImportCapabilities.fromJson);
  }

  Future<NasImportReceipt> preflightImport(Map<String, dynamic> manifest) async {
    final json = await _sendJson(method: 'POST', path: '/sync/import/preflight', body: manifest);
    return _parse(json, NasImportReceipt.fromJson);
  }

  Future<NasImportReceipt> confirmImport({required String importId,
    required String deviceId, required String checkpoint, required String fingerprint}) async {
    final json = await _sendJson(method: 'POST',
      path: '/sync/import/${Uri.encodeComponent(importId)}/confirm',
      body: {'device_id': deviceId, 'checkpoint': checkpoint,
        'fingerprint': fingerprint, 'unsettled_outbox_count': 0});
    return _parse(json, NasImportReceipt.fromJson);
  }

  Future<NasImportReceipt> getImport({required String importId, required String deviceId}) async {
    final json = await _sendJson(method: 'GET',
      path: '/sync/import/${Uri.encodeComponent(importId)}',
      queryParameters: {'device_id': deviceId});
    return _parse(json, NasImportReceipt.fromJson);
  }

  Future<NasImportHistoryPage> importHistory({required String deviceId,
    int after = 0, int until = 0, int limit = 100}) async {
    if (after < 0 || until < 0 || (until != 0 && after > until) || limit < 1 || limit > 500) {
      throw ArgumentError('invalid history page bounds');
    }
    final json = await _sendJson(method: 'GET', path: '/sync/import/history',
      queryParameters: {'device_id': deviceId, 'after': '$after',
        'until': '$until', 'limit': '$limit'});
    return _parse(json, NasImportHistoryPage.fromJson);
  }

  Future<NasSyncBootstrap> bootstrap({required String deviceId}) async {
    final json = await _sendJson(
      method: 'GET',
      path: '/sync/bootstrap',
      queryParameters: {'device_id': deviceId},
    );
    return _parse(json, NasSyncBootstrap.fromJson);
  }

  Future<NasSyncConfirmResult> confirmBootstrap({
    required String mode,
    required String deviceId,
    String? localWorkspaceId,
    int? snapshotCursor,
    String? checkpoint,
  }) async {
    final body = <String, dynamic>{'mode': mode, 'device_id': deviceId};
    if (localWorkspaceId != null && localWorkspaceId.trim().isNotEmpty) {
      body['local_workspace_id'] = localWorkspaceId;
    }
    if (snapshotCursor != null) body['snapshot_cursor'] = snapshotCursor;
    if (checkpoint != null && checkpoint.trim().isNotEmpty) {
      body['checkpoint'] = checkpoint;
    }
    final json = await _sendJson(
      method: 'POST',
      path: '/sync/bootstrap/confirm',
      body: body,
    );
    return _parse(json, NasSyncConfirmResult.fromJson);
  }

  Future<NasSyncPushResponse> push({
    required String deviceId,
    required int baseCursor,
    required List<NasSyncChange> changes,
  }) async {
    if (baseCursor < 0) {
      throw NasApiError.invalidResponse(const FormatException('base_cursor must be non-negative'));
    }
    if (changes.isEmpty || changes.length > 100) {
      throw NasApiError.invalidResponse(
        const FormatException('push changes must contain between 1 and 100 items'),
      );
    }
    for (final change in changes) {
      try {
        change.validateForPush();
      } on FormatException catch (error) {
        throw NasApiError.invalidResponse(error);
      }
    }
    final json = await _sendJson(
      method: 'POST',
      path: '/sync/push',
      body: {
        'device_id': deviceId,
        'base_cursor': baseCursor,
        'changes': changes.map((change) => change.toJson()).toList(growable: false),
      },
    );
    return _parse(json, NasSyncPushResponse.fromJson);
  }

  Future<NasSyncPullResponse> pull({
    required String deviceId,
    required int cursor,
    int limit = 100,
  }) async {
    if (cursor < 0 || limit < 1 || limit > 500) {
      throw NasApiError.invalidResponse(
        const FormatException('cursor must be non-negative and limit must be between 1 and 500'),
      );
    }
    final json = await _sendJson(
      method: 'GET',
      path: '/sync/pull',
      queryParameters: {
        'device_id': deviceId,
        'cursor': '$cursor',
        'limit': '$limit',
      },
    );
    return _parse(json, NasSyncPullResponse.fromJson);
  }

  Future<NasSyncConflictListResponse> listConflicts({
    required String deviceId,
    String? status,
    int? limit,
    int offset = 0,
  }) async {
    _requireNonEmpty(deviceId, 'device_id');
    if (limit != null && (limit < 1 || limit > 200)) {
      throw NasApiError.invalidResponse(
        const FormatException('limit must be between 1 and 200'),
      );
    }
    if (offset < 0) {
      throw NasApiError.invalidResponse(
        const FormatException('offset must be non-negative'),
      );
    }
    final queryParameters = <String, String>{'device_id': deviceId};
    final normalizedStatus = status?.trim();
    if (normalizedStatus != null && normalizedStatus.isNotEmpty) {
      queryParameters['status'] = normalizedStatus;
    }
    if (limit != null) queryParameters['limit'] = '$limit';
    if (offset != 0) queryParameters['offset'] = '$offset';
    final json = await _sendJson(
      method: 'GET',
      path: '/sync/conflicts',
      queryParameters: queryParameters,
    );
    return _parse(json, NasSyncConflictListResponse.fromJson);
  }

  Future<NasSyncConflictDetail> getConflict({
    required String deviceId,
    required String conflictId,
  }) async {
    _requireNonEmpty(deviceId, 'device_id');
    _requireNonEmpty(conflictId, 'conflict_id');
    final json = await _sendJson(
      method: 'GET',
      path: '/sync/conflicts/${Uri.encodeComponent(conflictId)}',
      queryParameters: {'device_id': deviceId},
    );
    return _parse(json, NasSyncConflictDetail.fromJson);
  }

  Future<NasSyncConflictResolveResponse> resolveConflict(
    NasSyncConflictResolveRequest request,
  ) async {
    _requireNonEmpty(request.deviceId, 'device_id');
    _requireNonEmpty(request.conflictId, 'conflict_id');
    if (request.expectedVersion < 0) {
      throw NasApiError.invalidResponse(
        const FormatException('expected_version must be non-negative'),
      );
    }
    final json = await _sendJson(
      method: 'POST',
      path:
          '/sync/conflicts/${Uri.encodeComponent(request.conflictId)}/resolve',
      body: request.toJson(),
    );
    return _parse(json, NasSyncConflictResolveResponse.fromJson);
  }

  /// Processing calls share authentication, refresh and late-session guards.
  Future<Map<String, dynamic>> processingRequest(String path, {
    String method = 'POST', Map<String, dynamic>? body,
    Map<String, String>? queryParameters,
    Duration timeout = const Duration(seconds: 100),
  }) async {
    await assertProcessingSession();
    // One deadline covers the entire media GET, including a token refresh
    // and its retry. Do not leave a large response downloading after timeout.
    final abort = method == 'GET' && path.startsWith('/media/') ? Completer<void>() : null;
    final request = _sendJson(method: method, path: path, body: body,
      queryParameters: queryParameters, timeout: timeout,
      requestGuard: assertProcessingSession, abort: abort);
    final result = abort == null ? await request : await request.timeout(timeout, onTimeout: () {
      abort.complete();
      throw NasApiError.timeout(TimeoutException('Media request deadline'));
    });
    await assertProcessingSession();
    return result;
  }

  Future<Map<String, dynamic>> streamAiAnalysis(
    Map<String, dynamic> body,
    void Function(String) onDelta,
  ) => _sendJson(
    method: 'POST',
    path: '/ai/analyze',
    body: body,
    requestGuard: assertProcessingSession,
    onDelta: onDelta,
  );

  Future<http.Response> _sendAiStream(
    Uri uri,
    Map<String, String> headers,
    String body,
    int sessionRevision,
    void Function(String) onDelta,
  ) async {
    final abort = Completer<void>();
    const timeout = Duration(seconds: 100);
    final deadline = Timer(timeout, abort.complete);
    var started = false;
    try {
      final request = http.AbortableRequest('POST', uri, abortTrigger: abort.future)
        ..followRedirects = false
        ..headers.addAll(headers)
        ..headers['Accept'] = 'text/event-stream'
        ..body = body;
      final response = await _client.send(request).timeout(timeout);
      final contentType = response.headers['content-type']?.split(';').first.trim();
      var receivedBytes = 0;
      final bytes = response.stream.map((chunk) {
        receivedBytes += chunk.length;
        if (receivedBytes > 16 * 1024 * 1024) {
          throw const FormatException('AI response exceeds limit');
        }
        return chunk;
      });
      if (response.statusCode != 200 || contentType != 'text/event-stream') {
        return await http.Response.fromStream(http.StreamedResponse(
          bytes, response.statusCode, headers: response.headers,
        ));
      }
      started = true;
      _requireCurrentSession(sessionRevision);
      final event = StringBuffer();
      await for (final line in bytes.transform(utf8.decoder).transform(const LineSplitter())) {
        if (line.startsWith('data:')) {
          if (event.isNotEmpty) event.writeln();
          event.write(line.substring(5).trimLeft());
        }
        if (line.isNotEmpty || event.isEmpty) continue;
        final payload = jsonDecode(event.toString());
        event.clear();
        _requireCurrentSession(sessionRevision);
        switch (payload) {
          case {'delta': final String delta}:
            onDelta(delta);
          case {'result': final Map<String, dynamic> result}:
            return http.Response(
              jsonEncode(result), 200, headers: {'content-type': 'application/json; charset=utf-8'},
            );
          default:
            throw const FormatException('invalid AI stream event');
        }
      }
      throw const FormatException('AI stream ended before the result');
    } on NasApiError {
      rethrow;
    } catch (_) {
      if (started) {
        throw NasApiError(
          kind: NasApiErrorKind.invalidResponse,
          code: 'AI_STREAM_INTERRUPTED',
          message: 'AI 回复中断，未收到完整结果。',
        );
      }
      if (abort.isCompleted) throw TimeoutException('AI request deadline');
      rethrow;
    } finally {
      deadline.cancel();
      if (!abort.isCompleted) abort.complete();
    }
  }

  Future<Map<String, dynamic>> _sendJson({
    required String method,
    required String path,
    Map<String, dynamic>? body,
    Map<String, String>? queryParameters,
    Duration? timeout,
    Future<void> Function()? requestGuard,
    bool retryOnUnauthorized = true,
    String? tokenOverride,
    void Function(String)? onDelta,
    Completer<void>? abort,
  }) async {
    final sessionRevision = _sessionRevision;
    if (requestGuard != null) {
      await requestGuard();
    }
    _requireCurrentSession(sessionRevision);
    final token = tokenOverride ??
        (_accessTokenProvider != null ? _accessTokenProvider() : _accessToken);
    if (token == null || token.trim().isEmpty) {
      throw NasApiError(
        kind: NasApiErrorKind.unauthorized,
        message: '当前没有有效的 NAS 登录凭证。',
        statusCode: 401,
      );
    }

    final uri = _baseUri.resolve(path.startsWith('/') ? path.substring(1) : path).replace(
          queryParameters: queryParameters,
        );
    final headers = <String, String>{
      'Accept': 'application/json',
      'Content-Type': 'application/json; charset=utf-8',
      'Authorization': 'Bearer ${token.trim()}',
    };

    late http.Response response;
    try {
      final encodedBody = body == null ? null : jsonEncode(body);
      switch (method) {
        case 'GET':
          if (abort == null) {
            response = await _client.get(uri, headers: headers).timeout(timeout ?? _requestTimeout);
          } else {
            if (abort.isCompleted) throw TimeoutException('Media request deadline');
            final request = http.AbortableRequest('GET', uri, abortTrigger: abort.future)
              ..headers.addAll(headers);
            response = await http.Response.fromStream(await _client.send(request));
          }
          break;
        case 'POST':
          response = onDelta == null ? await _client
              .post(uri, headers: headers, body: encodedBody)
              .timeout(timeout ?? _requestTimeout)
              : await _sendAiStream(uri, headers, encodedBody!, sessionRevision, onDelta);
          break;
        default:
          throw ArgumentError('Unsupported NAS sync HTTP method: $method');
      }
    } on TimeoutException catch (error) {
      throw NasApiError.timeout(error);
    } on http.ClientException catch (error) {
      throw NasApiError.network(error);
    } on NasApiError {
      rethrow;
    } catch (error) {
      throw NasApiError.network(error);
    }

    _requireCurrentSession(sessionRevision);
    if (abort?.isCompleted == true) throw NasApiError.timeout(TimeoutException('Media request deadline'));
    if (response.statusCode == 401 && retryOnUnauthorized && _refreshHandler != null) {
      final refreshedToken = await _refreshOnce();
      _requireCurrentSession(sessionRevision);
      if (abort?.isCompleted == true) throw NasApiError.timeout(TimeoutException('Media request deadline'));
      if (refreshedToken != null && refreshedToken.trim().isNotEmpty) {
        setAccessToken(refreshedToken);
        return _sendJson(
          method: method,
          path: path,
          body: body,
          queryParameters: queryParameters,
          timeout: timeout,
          requestGuard: requestGuard,
          retryOnUnauthorized: false,
          tokenOverride: refreshedToken,
          onDelta: onDelta,
          abort: abort,
        );
      }
    }

    if (onDelta != null) {
      await requestGuard?.call();
      _requireCurrentSession(sessionRevision);
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw NasApiError.fromResponse(response);
    }
    if (response.body.trim().isEmpty) {
      throw NasApiError.invalidResponse(const FormatException('empty response body'));
    }
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is! Map) throw const FormatException('response is not an object');
      return Map<String, dynamic>.from(decoded);
    } catch (error) {
      throw NasApiError.invalidResponse(error);
    }
  }

  void _requireCurrentSession(int revision) {
    final provider = _accessTokenProvider;
    if (_closed ||
        revision != _sessionRevision ||
        (_isSessionCurrent != null && !_isSessionCurrent()) ||
        (provider != null && (provider()?.trim().isEmpty ?? true))) {
      throw NasApiError(
        kind: NasApiErrorKind.unauthorized,
        message: 'NAS 登录会话已改变，请重新登录。',
        statusCode: 401,
      );
    }
  }

  Future<String?> _refreshOnce() {
    final existing = _refreshInFlight;
    if (existing != null) return existing;
    final handler = _refreshHandler;
    if (handler == null) return Future<String?>.value(null);
    final future = handler();
    _refreshInFlight = future;
    return future.whenComplete(() {
      if (identical(_refreshInFlight, future)) _refreshInFlight = null;
    });
  }

  T _parse<T>(Map<String, dynamic> json, T Function(Map<String, dynamic>) parser) {
    try {
      return parser(json);
    } on NasApiError {
      rethrow;
    } on FormatException catch (error) {
      throw NasApiError.invalidResponse(error);
    } on TypeError catch (error) {
      throw NasApiError.invalidResponse(error);
    }
  }
}

void _requireNonEmpty(String value, String field) {
  if (value.trim().isEmpty) {
    throw NasApiError.invalidResponse(
      FormatException('$field must be a non-empty string'),
    );
  }
}
