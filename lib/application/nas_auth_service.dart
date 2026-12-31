import '../data/nas/nas_api_client.dart';
import '../data/nas/nas_api_error.dart';
import '../domain/models/nas_models.dart';
import '../services/nas_credentials_service.dart';

enum NasAuthStatus {
  signedOut,
  restoring,
  signingIn,
  signingOut,
  authenticated,
  error,
}

class NasAuthSnapshot {
  const NasAuthSnapshot({
    required this.status,
    this.user,
    this.expiresAt,
    this.error,
  });

  const NasAuthSnapshot.signedOut()
      : status = NasAuthStatus.signedOut,
        user = null,
        expiresAt = null,
        error = null;

  final NasAuthStatus status;
  final NasUser? user;
  final DateTime? expiresAt;
  final NasApiError? error;

  bool get isAuthenticated => status == NasAuthStatus.authenticated;
}

/// Application-level NAS authentication flow.
///
/// This service deliberately stops at authentication/session management. It
/// does not implement family UI, device registration UI, or synchronization.
class NasAuthService {
  NasAuthService({
    required NasApiClient apiClient,
    required NasCredentialsService credentials,
    DateTime Function()? now,
  })  : _apiClient = apiClient,
        _credentials = credentials,
        _now = now ?? (() => DateTime.now().toUtc()) {
    _apiClient.setRefreshHandler(_refreshAccessTokenForClient);
  }

  final NasApiClient _apiClient;
  final NasCredentialsService _credentials;
  final DateTime Function() _now;

  NasAuthSnapshot _snapshot = const NasAuthSnapshot.signedOut();
  int _sessionGeneration = 0;
  int _tokenRevision = 0;
  bool _abandoned = false;
  bool _signingOut = false;
  Future<NasAuthSnapshot>? _refreshInFlight;
  Future<NasAuthResponse>? _pendingRotation;

  NasAuthSnapshot get snapshot => _snapshot;
  /// A successful login or refresh, including transparent HTTP 401 recovery.
  int get tokenRevision => _tokenRevision;
  bool get isAuthenticated => _snapshot.isAuthenticated;
  NasUser? get user => _snapshot.user;

  bool _isCurrent(int generation) =>
      !_abandoned && generation == _sessionGeneration;

  /// Invalidates pending responses without deleting persisted credentials.
  /// Used before loading a possibly changed connection configuration.
  void cancelPending() {
    _sessionGeneration++;
    _refreshInFlight = null;
    _pendingRotation = null;
    _apiClient.setAccessToken(null);
    _snapshot = const NasAuthSnapshot.signedOut();
  }

  /// Detaches an old server/client without deleting the persisted session.
  /// Any already-running network/storage work can no longer accept a result.
  void abandon() {
    _abandoned = true;
    cancelPending();
    _apiClient.setRefreshHandler(null);
  }

  Future<NasAuthSnapshot> restore() async {
    if (_abandoned || _signingOut) return _snapshot;
    final generation = ++_sessionGeneration;
    _refreshInFlight = null;
    _pendingRotation = null;
    _apiClient.setAccessToken(null);
    _snapshot = const NasAuthSnapshot(status: NasAuthStatus.restoring);
    try {
      final stored = await _credentials.readForServer(_apiClient.serverIdentity);
      if (!_isCurrent(generation)) return _snapshot;
      if (stored == null) {
        return _setSnapshot(const NasAuthSnapshot.signedOut());
      }

      _apiClient.setAccessToken(stored.accessToken);
      NasMeResponse me;
      try {
        me = await _apiClient.me();
      } on NasApiError catch (error) {
        if (!_isCurrent(generation)) return _snapshot;
        if (!error.isUnauthorized) rethrow;
        final refreshed = await refresh();
        if (!_isCurrent(generation) || !refreshed.isAuthenticated) return _snapshot;
        me = await _apiClient.me();
      }
      if (!_isCurrent(generation)) return _snapshot;
      if (me.user.id == stored.userId) {
        final latest = await _credentials.readForServer(_apiClient.serverIdentity);
        if (!_isCurrent(generation)) return _snapshot;
        return _setSnapshot(NasAuthSnapshot(
          status: NasAuthStatus.authenticated,
          user: me.user,
          expiresAt: latest?.expiresAt ?? stored.expiresAt,
        ));
      }
    } on NasApiError catch (error) {
      if (!_isCurrent(generation)) return _snapshot;
      return _setSnapshot(NasAuthSnapshot(status: NasAuthStatus.error, error: error));
    } catch (error) {
      if (!_isCurrent(generation)) return _snapshot;
      if (error is NasCredentialsException) cancelPending();
      rethrow;
    }
    // Invalidation advances the generation. Keep cleanup errors outside the
    // stale-response handlers so a failed secure-storage clear is observable.
    return invalidateSession();
  }

  Future<NasAuthSnapshot> register(NasRegisterRequest request) async {
    if (_abandoned) return _snapshot;
    final generation = _beginSignIn();
    try {
      final response = await _apiClient.register(request);
      return await _accept(response, generation);
    } catch (error) {
      if (!_isCurrent(generation)) return _snapshot;
      if (error is NasCredentialsException) cancelPending();
      rethrow;
    }
  }

  Future<NasAuthSnapshot> login(NasLoginRequest request) async {
    if (_abandoned) return _snapshot;
    final generation = _beginSignIn();
    try {
      final response = await _apiClient.login(request);
      return await _accept(response, generation);
    } catch (error) {
      if (!_isCurrent(generation)) return _snapshot;
      if (error is NasCredentialsException) cancelPending();
      rethrow;
    }
  }

  int _beginSignIn() {
    _signingOut = false;
    _refreshInFlight = null;
    _pendingRotation = null;
    _apiClient.setAccessToken(null);
    _snapshot = const NasAuthSnapshot(status: NasAuthStatus.signingIn);
    return ++_sessionGeneration;
  }

  Future<NasAuthSnapshot> refresh({String? deviceId}) {
    if (_abandoned ||
        _signingOut ||
        _snapshot.status == NasAuthStatus.signingIn) {
      return Future.value(_snapshot);
    }
    final existing = _refreshInFlight;
    if (existing != null) {
      if (deviceId == null) return existing;
      final generation = _sessionGeneration;
      return existing.then(
        (_) => _isCurrent(generation) ? refresh(deviceId: deviceId) : _snapshot,
      );
    }
    final operation = _refresh(_sessionGeneration, deviceId: deviceId);
    _refreshInFlight = operation;
    return operation.whenComplete(() {
      if (identical(_refreshInFlight, operation)) _refreshInFlight = null;
    });
  }

  Future<NasAuthSnapshot> _refresh(int generation, {String? deviceId}) async {
    try {
      final stored = await _credentials.readForServer(
        _apiClient.serverIdentity,
      );
      if (!_isCurrent(generation)) return _snapshot;
      if (stored == null) {
        _apiClient.setAccessToken(null);
        return _setSnapshot(const NasAuthSnapshot.signedOut());
      }
      final rotation = _apiClient.refresh(
        NasRefreshRequest(stored.refreshToken, deviceId: deviceId),
      );
      _pendingRotation = rotation;
      try {
        final response = await rotation;
        if (!_isCurrent(generation)) return _snapshot;
        // Approval changes the family scope, never the account. Check before
        // persisting a rotated pair or exposing it to a waiting transport.
        if (response.user.id == stored.userId &&
            (_snapshot.user == null || response.user.id == _snapshot.user!.id)) {
          return await _accept(response, generation);
        }
      } finally {
        if (identical(_pendingRotation, rotation)) _pendingRotation = null;
      }
    } on NasApiError catch (error) {
      if (!_isCurrent(generation)) return _snapshot;
      if (!error.isUnauthorized) rethrow;
    } catch (error) {
      if (!_isCurrent(generation)) return _snapshot;
      if (error is NasCredentialsException) cancelPending();
      rethrow;
    }
    return invalidateSession();
  }

  /// Clears the local session after a definitive authentication failure.
  Future<NasAuthSnapshot> invalidateSession() async {
    final generation = ++_sessionGeneration;
    _refreshInFlight = null;
    _pendingRotation = null;
    _apiClient.setAccessToken(null);
    _snapshot = const NasAuthSnapshot.signedOut();
    await _credentials.clearIfCurrent(isCurrent: () => _isCurrent(generation));
    return _snapshot;
  }

  Future<void> logout({bool allDevices = false}) async {
    if (_abandoned || _signingOut) return;
    final pending = _pendingRotation;
    final userId = _snapshot.user?.id;
    // Invalidate before the first await, not after the remote logout completes.
    _signingOut = true;
    final generation = ++_sessionGeneration;
    _refreshInFlight = null;
    _pendingRotation = null;
    _apiClient.setAccessToken(null);
    _snapshot = const NasAuthSnapshot.signedOut();
    Object? failure;

    Future<void> revoke(String access, String refresh) {
      if (allDevices) return _apiClient.logoutAll(accessToken: access);
      return _apiClient.logout(NasRefreshRequest(refresh), accessToken: access);
    }

    try {
      final stored = await _credentials.readForServer(_apiClient.serverIdentity);
      if (!_isCurrent(generation)) return;
      await _credentials.clearIfCurrent(isCurrent: () => _isCurrent(generation));
      if (!_isCurrent(generation)) return;
      if (stored == null && pending != null) {
        // A rotation may have invalidated the storage commit marker already.
        final pair = await pending;
        if (!_isCurrent(generation)) return;
        if (userId != null && pair.user.id != userId) {
          throw NasApiError.invalidResponse();
        }
        await revoke(pair.accessToken, pair.refreshToken);
        return;
      }
      if (stored == null || (userId != null && stored.userId != userId)) {
        if (allDevices || userId != null) {
          throw NasApiError(
            kind: NasApiErrorKind.unauthorized,
            message: '未能核对当前 NAS 账号。',
          );
        }
        return;
      }

      // Never restore credentials to the client or secure storage. If the
      // bearer expired, use one rotation solely to complete this revocation.
      try {
        await revoke(stored.accessToken, stored.refreshToken);
      } on NasApiError catch (error) {
        if (!error.isUnauthorized || !_isCurrent(generation)) rethrow;
        final pair = await (pending ??
            _apiClient.refresh(NasRefreshRequest(stored.refreshToken)));
        if (!_isCurrent(generation)) return;
        if (stored.userId != null && pair.user.id != stored.userId) rethrow;
        await revoke(pair.accessToken, pair.refreshToken);
      }
    } catch (error) {
      failure = error;
    } finally {
      if (_isCurrent(generation)) {
        _apiClient.setAccessToken(null);
        _snapshot = const NasAuthSnapshot.signedOut();
        try {
          await _credentials.clearIfCurrent(isCurrent: () => _isCurrent(generation));
        } catch (error) {
          failure = error;
        }
        if (_isCurrent(generation)) _signingOut = false;
      }
    }
    if (failure != null && _isCurrent(generation)) throw failure;
  }

  Future<String?> _refreshAccessTokenForClient() async {
    final generation = _sessionGeneration;
    final refreshed = await refresh();
    if (!_isCurrent(generation) || !refreshed.isAuthenticated) return null;
    return _apiClient.accessToken;
  }

  Future<NasAuthSnapshot> _accept(NasAuthResponse response, int generation) async {
    if (!_isCurrent(generation)) return _snapshot;
    final now = _now().toUtc();
    final accepted = await _credentials.saveIfCurrent(
      response,
      now: now,
      serverIdentity: _apiClient.serverIdentity,
      isCurrent: () => _isCurrent(generation),
    );
    if (!accepted || !_isCurrent(generation)) return _snapshot;
    _apiClient.setAccessToken(response.accessToken);
    _tokenRevision++;
    return _setSnapshot(NasAuthSnapshot(
      status: NasAuthStatus.authenticated,
      user: response.user,
      expiresAt: now.add(Duration(seconds: response.expiresIn)),
    ));
  }

  NasAuthSnapshot _setSnapshot(NasAuthSnapshot snapshot) {
    _snapshot = snapshot;
    return snapshot;
  }
}
