import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../application/nas_auth_service.dart';
import '../../application/nas_connection_service.dart';
import '../../application/nas_family_service.dart';
import '../../data/nas/nas_api_client.dart';
import '../../data/nas/nas_sync_api.dart';
import '../../data/nas/nas_api_error.dart';
import '../../data/nas/nas_family_device_api.dart';
import '../../data/repositories/nas_smart_home_repository.dart';
import '../../data/repositories/sync_workspace_repository.dart';
import '../../domain/inventory/calendar_date.dart';
import '../../domain/models/nas_family_device_models.dart';
import '../../domain/models/nas_models.dart';
import '../../application/settings_service.dart';
import '../../services/nas_credentials_service.dart';

const nasDeviceIdKey = 'nas_device_id';

enum NasAccountStatus {
  unconfigured,
  restoring,
  signedOut,
  signingIn,
  signingOut,
  authenticated,
  error,
}

enum NasFamilyStatus {
  idle,
  loading,
  available,
  missing,
  inviteRequired,
  error,
}

enum NasDeviceStatus {
  idle,
  loading,
  ready,
  needsRegistration,
  error,
}

class NasFamilyState {
  const NasFamilyState({
    this.status = NasFamilyStatus.idle,
    this.current,
    this.members = const <NasFamilyMemberDto>[],
    this.errorMessage,
    this.membersErrorMessage,
  });

  final NasFamilyStatus status;
  final NasFamilyResponseDto? current;
  final List<NasFamilyMemberDto> members;
  final String? errorMessage;
  final String? membersErrorMessage;

  bool get hasFamily => current != null && status == NasFamilyStatus.available;
  String? get familyId => current?.family.id;

  NasFamilyState copyWith({
    NasFamilyStatus? status,
    NasFamilyResponseDto? current,
    bool clearCurrent = false,
    List<NasFamilyMemberDto>? members,
    String? errorMessage,
    bool clearError = false,
    String? membersErrorMessage,
    bool clearMembersError = false,
  }) {
    return NasFamilyState(
      status: status ?? this.status,
      current: clearCurrent ? null : current ?? this.current,
      members: members ?? this.members,
      errorMessage: clearError ? null : errorMessage ?? this.errorMessage,
      membersErrorMessage: clearMembersError
          ? null
          : membersErrorMessage ?? this.membersErrorMessage,
    );
  }
}

class NasDeviceState {
  const NasDeviceState({
    this.status = NasDeviceStatus.idle,
    this.devices = const <NasDeviceDto>[],
    this.currentDeviceId,
    this.errorMessage,
  });

  final NasDeviceStatus status;
  final List<NasDeviceDto> devices;
  final String? currentDeviceId;
  final String? errorMessage;

  NasDeviceDto? get currentDevice {
    final id = currentDeviceId;
    if (id == null) return null;
    for (final device in devices) {
      if (device.id == id) return device;
    }
    return null;
  }

  NasDeviceState copyWith({
    NasDeviceStatus? status,
    List<NasDeviceDto>? devices,
    String? currentDeviceId,
    bool clearCurrentDevice = false,
    String? errorMessage,
    bool clearError = false,
  }) {
    return NasDeviceState(
      status: status ?? this.status,
      devices: devices ?? this.devices,
      currentDeviceId: clearCurrentDevice
          ? null
          : currentDeviceId ?? this.currentDeviceId,
      errorMessage: clearError ? null : errorMessage ?? this.errorMessage,
    );
  }
}

class NasAccountState {
  const NasAccountState({
    required this.status,
    required this.auth,
    this.family = const NasFamilyState(),
    this.devices = const NasDeviceState(),
    this.errorMessage,
  });

  const NasAccountState.initial()
      : status = NasAccountStatus.unconfigured,
        auth = const NasAuthSnapshot.signedOut(),
        family = const NasFamilyState(),
        devices = const NasDeviceState(),
        errorMessage = null;

  final NasAccountStatus status;
  final NasAuthSnapshot auth;
  final NasFamilyState family;
  final NasDeviceState devices;
  final String? errorMessage;

  bool get isLoading => status == NasAccountStatus.restoring ||
      status == NasAccountStatus.signingIn ||
      status == NasAccountStatus.signingOut ||
      family.status == NasFamilyStatus.loading ||
      devices.status == NasDeviceStatus.loading;

  bool get isAuthenticated => auth.isAuthenticated;

  bool get hasBoundDevice {
    final device = devices.currentDevice;
    return devices.status == NasDeviceStatus.ready &&
        device != null &&
        device.revokedAt == null;
  }

  NasAccountState copyWith({
    NasAccountStatus? status,
    NasAuthSnapshot? auth,
    NasFamilyState? family,
    NasDeviceState? devices,
    String? errorMessage,
    bool clearError = false,
  }) {
    return NasAccountState(
      status: status ?? this.status,
      auth: auth ?? this.auth,
      family: family ?? this.family,
      devices: devices ?? this.devices,
      errorMessage: clearError ? null : errorMessage ?? this.errorMessage,
    );
  }
}

/// Coordinates the NAS session, current family and this device's membership.
///
/// This is deliberately a presentation-facing state layer around the existing
/// application/data services. It does not perform synchronization or expose
/// Home Assistant state. A missing family is represented as a normal state so
/// the UI can offer create/join actions without treating it as a network error.
class NasAccountController extends StateNotifier<NasAccountState> {
  NasAccountController({
    required SettingsService settings,
    required NasConnectionService connection,
    required NasCredentialsService credentials,
    NasApiClient Function(String)? apiClientFactory,
  })  : _settings = settings,
        _connection = connection,
        _credentials = credentials,
        _apiClientFactory = apiClientFactory ?? ((url) => NasApiClient(url)),
        super(const NasAccountState.initial());

  final SettingsService _settings;
  final NasConnectionService _connection;
  final NasCredentialsService _credentials;
  final NasApiClient Function(String) _apiClientFactory;

  NasApiClient? _apiClient;
  NasAuthService? _authService;
  NasFamilyService? _familyService;
  String? _configuredServerUrl;
  int _sessionRevision = 0;

  String? get serverIdentity => state.isAuthenticated ? _apiClient?.serverIdentity : null;
  NasAccountState get snapshot => state;

  bool _isCurrentSession(int revision) => mounted && revision == _sessionRevision;

  // Every explicit restore rereads the endpoint. Reusing an old in-flight
  // restore could hide a server URL change; revisions discard stale results.
  Future<void> restore() => _restoreInternal();

  Future<void> _restoreInternal() async {
    final revision = ++_sessionRevision;
    _authService?.cancelPending();
    state = state.copyWith(
      status: NasAccountStatus.restoring,
      auth: const NasAuthSnapshot(status: NasAuthStatus.restoring),
      family: const NasFamilyState(),
      devices: const NasDeviceState(),
      clearError: true,
    );

    try {
      final connectionState = await _connection.loadState();
      if (!_isCurrentSession(revision)) return;
      final serverUrl = connectionState.serverUrl.trim();
      if (serverUrl.isEmpty) {
        _clearRuntime();
        if (mounted) {
          state = const NasAccountState.initial();
        }
        return;
      }

      _configure(serverUrl);
      final auth = await _authService!.restore();
      if (!_isCurrentSession(revision)) return;
      if (!auth.isAuthenticated) {
        state = state.copyWith(
          status: _accountStatusFor(auth),
          auth: auth,
          family: const NasFamilyState(),
          devices: const NasDeviceState(),
          errorMessage: auth.error?.message,
          clearError: auth.error == null,
        );
        return;
      }

      state = state.copyWith(
        status: NasAccountStatus.authenticated,
        auth: auth,
        clearError: true,
      );
      await refreshFamilyAndDevices();
    } catch (error) {
      if (_isCurrentSession(revision)) await _handleFailure(error);
    }
  }

  Future<void> login(NasLoginRequest request) async {
    await _runAuthOperation(() => _authService!.login(request));
  }

  Future<void> register(NasRegisterRequest request) async {
    await _runAuthOperation(() => _authService!.register(request));
  }

  /// Shares the auth-owned transport without giving the feature ownership of
  /// credentials, refresh rotation or the account client's lifetime.
  NasSmartHomeRepository createHomeAssistantRepository() {
    final client = _apiClient;
    final auth = _authService;
    final revision = _sessionRevision;
    final family = state.family.current;
    final deviceId = state.devices.currentDeviceId;
    return NasSmartHomeRepository.withSession(
      client,
      isSessionCurrent: () => _isCurrentSession(revision) &&
          state.isAuthenticated && auth?.isAuthenticated == true &&
          client?.hasAccessToken == true &&
          state.family.hasFamily && state.hasBoundDevice &&
          state.devices.currentDeviceId == deviceId &&
          identical(state.family.current, family),
    );
  }

  /// Creates a sync transport sharing this controller's authenticated NAS
  /// session. The returned client owns its HTTP connection and must be closed
  /// by the caller. It is null until the server, login and session are ready.
  NasSyncApi? createSyncApi({bool Function()? isWorkspaceCurrent}) {
    final baseUrl = _configuredServerUrl;
    final authService = _authService;
    final apiClient = _apiClient;
    final revision = _sessionRevision;
    bool current() => _isCurrentSession(revision) && (isWorkspaceCurrent?.call() ?? true);
    if (baseUrl == null || authService == null || !state.isAuthenticated) {
      return null;
    }
    final api = NasSyncApi(
      baseUrl,
      accessTokenProvider: () => current() ? apiClient?.accessToken : null,
      isSessionCurrent: current,
    );
    api.setRefreshHandler(() async {
      if (!current()) return null;
      final refreshed = await authService.refresh();
      if (!current()) return null;
      if (!refreshed.isAuthenticated) {
        if (mounted) {
          _setSignedOut(refreshed.error?.message);
        }
        return null;
      }
      if (mounted) {
        state = state.copyWith(
          status: NasAccountStatus.authenticated,
          auth: refreshed,
          clearError: true,
        );
      }
      return apiClient?.accessToken;
    });
    return api;
  }

  Future<void> refreshSession() async {
    if (state.status == NasAccountStatus.restoring ||
        state.status == NasAccountStatus.signingIn ||
        state.status == NasAccountStatus.signingOut) {
      return;
    }
    final authService = _authService;
    if (authService == null) {
      await restore();
      return;
    }
    final revision = _sessionRevision;
    try {
      final auth = await authService.refresh();
      if (!_isCurrentSession(revision)) return;
      if (!auth.isAuthenticated) {
        _setSignedOut(auth.error?.message);
        return;
      }
      state = state.copyWith(
        status: NasAccountStatus.authenticated,
        auth: auth,
        clearError: true,
      );
      await refreshFamilyAndDevices();
    } catch (error) {
      if (_isCurrentSession(revision)) await _handleFailure(error);
    }
  }

  Future<void> logout({bool allDevices = false}) async {
    if (state.status == NasAccountStatus.signingOut) return;
    final revision = ++_sessionRevision;
    final authService = _authService;
    state = state.copyWith(
      status: NasAccountStatus.signingOut,
      auth: const NasAuthSnapshot(status: NasAuthStatus.signingOut),
      clearError: true,
    );
    if (authService == null) {
      _setSignedOut();
      return;
    }

    try {
      await authService.logout(allDevices: allDevices);
      if (_isCurrentSession(revision)) _setSignedOut();
    } catch (error) {
      if (!_isCurrentSession(revision)) return;
      if (error is NasCredentialsException) {
        _setSignedOut('无法确认本机凭据已清除，请检查安全存储并重新登录后退出所有设备。');
        return;
      }
      final scope = allDevices ? '所有设备' : '本次登录';
      _setSignedOut('本机已退出，未能确认 NAS 已注销$scope。请联网后重新登录并选择“退出所有设备”。');
    }
  }

  Future<void> refreshFamilyAndDevices() async {
    final familyService = _familyService;
    if (!state.isAuthenticated || familyService == null) return;

    final revision = _sessionRevision;
    state = state.copyWith(
      family: state.family.copyWith(
        status: NasFamilyStatus.loading,
        clearError: true,
        clearMembersError: true,
      ),
      devices: const NasDeviceState(status: NasDeviceStatus.idle),
      clearError: true,
    );

    try {
      final family = await familyService.currentFamily();
      if (!_isCurrentSession(revision)) return;
      state = state.copyWith(
        family: NasFamilyState(
          status: NasFamilyStatus.available,
          current: family,
        ),
        devices: const NasDeviceState(status: NasDeviceStatus.loading),
      );
      await _persistFamilyTimeZone(family, revision);
      await _loadMembers(familyService);
      if (!_isCurrentSession(revision) || !state.isAuthenticated) return;
      await _loadDevices(familyService);
    } on NasApiError catch (error) {
      if (!_isCurrentSession(revision)) return;
      if (error.isUnauthorized) {
        await _expireSession(error.message);
        return;
      }
      if (error.reason == NasApiErrorReason.currentFamilyMissing) {
        state = state.copyWith(
          family: const NasFamilyState(status: NasFamilyStatus.missing),
          devices: const NasDeviceState(),
          clearError: true,
        );
        return;
      }
      final message = _familyConnectionMessage(error);
      state = state.copyWith(
        family: NasFamilyState(
          status: NasFamilyStatus.error,
          errorMessage: message,
        ),
        devices: const NasDeviceState(),
        errorMessage: message,
      );
    } catch (error) {
      if (_isCurrentSession(revision)) await _handleFailure(error);
    }
  }

  Future<void> _loadMembers(NasFamilyService familyService) async {
    final revision = _sessionRevision;
    try {
      final members = await familyService.listMembers();
      if (!_isCurrentSession(revision) || !state.isAuthenticated) return;
      state = state.copyWith(
        family: state.family.copyWith(
          members: members,
          clearMembersError: true,
        ),
      );
    } catch (error) {
      if (!_isCurrentSession(revision)) return;
      state = state.copyWith(
        family: state.family.copyWith(membersErrorMessage: _messageFor(error)),
      );
      if (error is NasApiError && error.isUnauthorized) {
        await _expireSession(error.message);
      }
    }
  }

  Future<void> _loadDevices(NasFamilyService familyService) async {
    final revision = _sessionRevision;
    if (!_isCurrentSession(revision)) return;
    state = state.copyWith(
      devices: state.devices.copyWith(
        status: NasDeviceStatus.loading,
        clearError: true,
      ),
    );
    try {
      final devices = await familyService.listDevices();
      final currentDeviceId = await _readDeviceId();
      if (!_isCurrentSession(revision) || !state.isAuthenticated) return;
      final matched = _currentDeviceId(devices, currentDeviceId);
      if (matched != null && !await _authorizeSyncDevice(matched, revision)) return;
      if (!_isCurrentSession(revision)) return;
      state = state.copyWith(
        devices: NasDeviceState(
          status: matched == null
              ? NasDeviceStatus.needsRegistration
              : NasDeviceStatus.ready,
          devices: List<NasDeviceDto>.unmodifiable(devices),
          currentDeviceId: matched,
        ),
      );
    } catch (error) {
      if (!_isCurrentSession(revision)) return;
      state = state.copyWith(
        devices: NasDeviceState(
          status: NasDeviceStatus.error,
          devices: state.devices.devices,
          currentDeviceId: state.devices.currentDeviceId,
          errorMessage: _messageFor(error),
        ),
      );
      if (error is NasApiError && error.isUnauthorized) {
        await _expireSession(error.message);
      }
    }
  }

  Future<void> createFamily(String name) async {
    final familyService = _familyService;
    if (familyService == null) {
      _setFamilyError('请先配置并登录 NAS。');
      return;
    }
    final normalized = name.trim();
    if (normalized.isEmpty) {
      _setFamilyError('家庭名称不能为空。');
      return;
    }
    await _changeFamily(() => familyService.createFamily(normalized));
  }

  Future<void> initializeFamily() async {
    final service = _familyService;
    if (service == null ||
        !state.isAuthenticated ||
        state.family.status != NasFamilyStatus.missing) {
      return;
    }
    await _changeFamily(service.initializeFamily, initializing: true);
  }

  Future<void> joinFamily(String code) async {
    final familyService = _familyService;
    if (familyService == null) {
      _setFamilyError('请先配置并登录 NAS。');
      return;
    }
    final normalized = code.trim();
    if (normalized.isEmpty) {
      _setFamilyError('邀请码不能为空。');
      return;
    }
    await _changeFamily(() => familyService.joinFamily(normalized));
  }

  Future<NasFamilyInviteDto?> createInvite({
    int expiresInHours = 72,
    int maxUses = 1,
  }) async {
    final revision = _sessionRevision;
    final familyService = _familyService;
    if (familyService == null) {
      _setFamilyError('请先配置并登录 NAS。');
      return null;
    }
    if (!state.family.hasFamily) {
      _setFamilyError('请先加入或创建家庭。');
      return null;
    }
    try {
      final invite = await familyService.createInvite(
        expiresInHours: expiresInHours,
        maxUses: maxUses,
      );
      return _isCurrentSession(revision) ? invite : null;
    } catch (error) {
      if (_isCurrentSession(revision)) await _handleFailure(error);
      return null;
    }
  }

  /// Connection setup prepares this installation without a device-name dialog.
  /// Retry transient discovery failures; never reactivate a revoked device.
  Future<void> prepareCurrentDevice() async {
    if (!state.isAuthenticated || !state.family.hasFamily) return;
    final revision = _sessionRevision;
    final familyId = state.family.familyId;
    final service = _familyService;
    if (service != null &&
        (state.devices.status == NasDeviceStatus.error || state.devices.status == NasDeviceStatus.idle)) {
      await _loadDevices(service);
      if (!_isCurrentSession(revision) || state.family.familyId != familyId) return;
    }
    if (state.devices.status == NasDeviceStatus.needsRegistration) {
      final stored = await _readDeviceId();
      if (!_isCurrentSession(revision) || state.family.familyId != familyId ||
          state.devices.status != NasDeviceStatus.needsRegistration) {
        return;
      }
      if (state.devices.devices.any((device) => device.id == stored && device.revokedAt != null)) {
        _setDeviceError('此设备已被撤销，自动连接已暂停；请联系家庭创建者核实。');
        return;
      }
      await registerCurrentDevice(deviceName: 'MomoBox ${_platformName()}');
    }
  }

  Future<void> registerCurrentDevice({
    required String deviceName,
    String? platform,
    String? appVersion,
  }) async {
    final revision = _sessionRevision;
    final familyService = _familyService;
    if (familyService == null) {
      _setDeviceError('请先配置并登录 NAS。');
      return;
    }
    if (!state.family.hasFamily) {
      _setDeviceError('请先加入或创建家庭。');
      return;
    }
    final normalizedName = deviceName.trim();
    if (normalizedName.isEmpty) {
      _setDeviceError('设备名称不能为空。');
      return;
    }

    state = state.copyWith(
      devices: state.devices.copyWith(
        status: NasDeviceStatus.loading,
        clearError: true,
      ),
      clearError: true,
    );
    try {
      final deviceId = await _ensureDeviceId();
      if (!_isCurrentSession(revision)) return;
      final device = await familyService.registerDevice(
        deviceId: deviceId,
        deviceName: normalizedName,
        platform: platform ?? _platformName(),
        appVersion: appVersion,
      );
      if (!_isCurrentSession(revision)) return;
      if (!await _authorizeSyncDevice(device.id, revision)) return;
      if (!_isCurrentSession(revision)) return;
      final devices = <NasDeviceDto>[
        ...state.devices.devices.where((item) => item.id != device.id),
        device,
      ];
      state = state.copyWith(
        devices: NasDeviceState(
          status: NasDeviceStatus.ready,
          devices: List<NasDeviceDto>.unmodifiable(devices),
          currentDeviceId: device.id,
        ),
        clearError: true,
      );
    } catch (error) {
      if (_isCurrentSession(revision)) await _handleDeviceFailure(error);
    }
  }

  Future<bool> _authorizeSyncDevice(String deviceId, int revision) async {
    final NasAuthSnapshot auth;
    try {
      auth = await _authService!.refresh(deviceId: deviceId);
    } on NasApiError catch (error) {
      if (error.kind == NasApiErrorKind.validation) {
        throw NasApiError(kind: error.kind, code: error.code, statusCode: error.statusCode,
          message: 'NAS 未接受设备身份绑定，请更新 NAS 后端，再重新登录并重试连接。');
      }
      rethrow;
    }
    if (!_isCurrentSession(revision)) return false;
    if (!auth.isAuthenticated) {
      _setSignedOut('设备身份核验失败，请重新登录 NAS 并重试连接。');
      return false;
    }
    state = state.copyWith(auth: auth);
    return true;
  }

  Future<void> revokeDevice(String deviceId) async {
    final revision = _sessionRevision;
    final familyService = _familyService;
    if (familyService == null) {
      _setDeviceError('请先配置并登录 NAS。');
      return;
    }
    final normalized = deviceId.trim();
    if (normalized.isEmpty) {
      _setDeviceError('设备标识不能为空。');
      return;
    }
    state = state.copyWith(
      devices: state.devices.copyWith(
        status: NasDeviceStatus.loading,
        clearError: true,
      ),
      clearError: true,
    );
    try {
      await familyService.revokeDevice(normalized);
      if (!_isCurrentSession(revision)) return;
      final remaining = state.devices.devices
          .where((device) => device.id != normalized)
          .toList(growable: false);
      final currentId = state.devices.currentDeviceId == normalized
          ? null
          : state.devices.currentDeviceId;
      state = state.copyWith(
        devices: NasDeviceState(
          status: currentId == null
              ? NasDeviceStatus.needsRegistration
              : NasDeviceStatus.ready,
          devices: List<NasDeviceDto>.unmodifiable(remaining),
          currentDeviceId: currentId,
        ),
        clearError: true,
      );
    } catch (error) {
      if (_isCurrentSession(revision)) await _handleDeviceFailure(error);
    }
  }

  Future<void> _runAuthOperation(
    Future<NasAuthSnapshot> Function() operation,
  ) async {
    final revision = ++_sessionRevision;
    _authService?.cancelPending();
    // Hide the old account before the first await, including same-endpoint
    // re-login where _configure reuses the existing auth/client objects.
    state = state.copyWith(
      status: NasAccountStatus.signingIn,
      auth: const NasAuthSnapshot(status: NasAuthStatus.signingIn),
      family: const NasFamilyState(),
      devices: const NasDeviceState(),
      clearError: true,
    );
    try {
      await _ensureConfigured(revision);
      if (!_isCurrentSession(revision)) return;
      final auth = await operation();
      if (!_isCurrentSession(revision)) return;
      if (!auth.isAuthenticated) {
        state = state.copyWith(
          status: _accountStatusFor(auth),
          auth: auth,
          family: const NasFamilyState(),
          devices: const NasDeviceState(),
          errorMessage: auth.error?.message,
          clearError: auth.error == null,
        );
        return;
      }
      state = state.copyWith(
        status: NasAccountStatus.authenticated,
        auth: auth,
        family: const NasFamilyState(),
        devices: const NasDeviceState(),
        clearError: true,
      );
      await refreshFamilyAndDevices();
    } catch (error) {
      if (_isCurrentSession(revision)) await _handleFailure(error);
    }
  }

  Future<void> _changeFamily(
    Future<NasFamilyResponseDto> Function() operation, {
    bool initializing = false,
  }) async {
    if (!state.isAuthenticated) {
      _setFamilyError('请先登录 NAS 账号。');
      return;
    }
    final revision = _sessionRevision;
    final familyService = _familyService;
    if (familyService == null) {
      _setFamilyError('请先配置并登录 NAS。');
      return;
    }
    state = state.copyWith(
      family: state.family.copyWith(
        status: NasFamilyStatus.loading,
        clearError: true,
        clearMembersError: true,
      ),
      devices: const NasDeviceState(),
      clearError: true,
    );
    try {
      final family = await operation();
      if (!_isCurrentSession(revision)) return;
      // The create/join response has no tokens. Refresh before publishing the
      // new family so HA, members and devices use its server-issued scope.
      final auth = await _authService!.refresh();
      if (!_isCurrentSession(revision)) return;
      if (!auth.isAuthenticated) {
        _setSignedOut(auth.error?.message ?? '家庭已保存，请重新登录 NAS 以更新家庭身份。');
        return;
      }
      state = state.copyWith(
        auth: auth,
        family: NasFamilyState(
          status: NasFamilyStatus.available,
          current: family,
        ),
        devices: const NasDeviceState(status: NasDeviceStatus.loading),
        clearError: true,
      );
      await _persistFamilyTimeZone(family, revision);
      await _loadMembers(familyService);
      if (!_isCurrentSession(revision) || !state.isAuthenticated) return;
      await _loadDevices(familyService);
    } catch (error) {
      if (!_isCurrentSession(revision)) return;
      if (error is NasApiError && error.isUnauthorized) {
        await _expireSession(error.message);
      } else if (initializing && error is NasApiError) {
        if (error.reason == NasApiErrorReason.familyInviteRequired) {
          state = state.copyWith(
            family: NasFamilyState(
              status: NasFamilyStatus.inviteRequired,
              errorMessage: error.message,
            ),
          );
        } else {
          _setFamilyError(_familyConnectionMessage(error));
        }
      } else {
        _setFamilyError(_messageFor(error));
      }
    }
  }

  String _familyConnectionMessage(NasApiError error) =>
      error.kind == NasApiErrorKind.notFound
          ? 'NAS 家庭接口未找到（HTTP 404）。请核对 NAS 地址、反向代理及 App 与后端版本。'
          : error.message;

  Future<void> _ensureConfigured(int revision) async {
    final connectionState = await _connection.loadState();
    if (!_isCurrentSession(revision)) return;
    final serverUrl = connectionState.serverUrl.trim();
    if (serverUrl.isEmpty) {
      throw const _NasAccountException('请先在 NAS 设置中保存服务器地址。');
    }
    _configure(serverUrl);
  }

  Future<void> _persistFamilyTimeZone(NasFamilyResponseDto response, int revision) async {
    final rawOwner = await _settings.getValue(syncWorkspaceBindingKey);
    if (!_isCurrentSession(revision) || rawOwner == null) return;
    final SyncWorkspaceIdentity owner;
    try {
      owner = SyncWorkspaceIdentity.decode(rawOwner);
    } on FormatException {
      // A corrupt local sync binding is handled by workspace access. It must
      // not make an otherwise valid family response fail to load.
      return;
    }
    if (owner.endpoint != serverIdentity || owner.userId != state.auth.user?.id ||
        owner.familyId != response.family.id || !identical(state.family.current, response)) {
      return;
    }
    CalendarDate.validateTimeZone(response.family.timeZone);
    if (!_isCurrentSession(revision)) return;
    await _settings.setValue('sync_family_time_zone:${owner.familyId}', response.family.timeZone);
  }

  void _configure(String serverUrl) {
    final normalized = NasConnectionService.normalizeServerUrl(serverUrl);
    if (normalized == null) {
      throw const _NasAccountException('NAS 地址无效，请先检查连接配置。');
    }
    if (_configuredServerUrl == normalized && _authService != null) return;

    _authService?.abandon();
    _apiClient?.close();
    final apiClient = _apiClientFactory(normalized);
    _apiClient = apiClient;
    _authService = NasAuthService(
      apiClient: apiClient,
      credentials: _credentials,
    );
    _familyService = NasFamilyService(NasFamilyDeviceApi(apiClient: apiClient));
    _configuredServerUrl = normalized;
  }

  Future<String?> _readDeviceId() async {
    final value = await _settings.getValue(nasDeviceIdKey);
    final normalized = value?.trim();
    return normalized == null || normalized.isEmpty ? null : normalized;
  }

  Future<String> _ensureDeviceId() async {
    final existing = await _readDeviceId();
    if (existing != null) return existing;
    final generated = const Uuid().v4();
    await _settings.setValue(nasDeviceIdKey, generated);
    return generated;
  }

  String? _currentDeviceId(List<NasDeviceDto> devices, String? persistedId) {
    for (final device in devices) {
      if (device.isCurrent == true && device.revokedAt == null) return device.id;
    }
    if (persistedId != null) {
      for (final device in devices) {
        if (device.id == persistedId && device.revokedAt == null) return device.id;
      }
    }
    return null;
  }

  void _setFamilyError(String message) {
    if (!mounted) return;
    state = state.copyWith(
      family: state.family.copyWith(
        status: NasFamilyStatus.error,
        errorMessage: message,
      ),
      errorMessage: message,
    );
  }

  void _setDeviceError(String message) {
    if (!mounted) return;
    state = state.copyWith(
      devices: state.devices.copyWith(
        status: NasDeviceStatus.error,
        errorMessage: message,
      ),
      errorMessage: message,
    );
  }

  Future<void> _handleDeviceFailure(Object error) async {
    if (!mounted) return;
    final message = _messageFor(error);
    state = state.copyWith(
      devices: state.devices.copyWith(
        status: NasDeviceStatus.error,
        errorMessage: message,
      ),
      errorMessage: message,
    );
    if (error is NasApiError && error.isUnauthorized) {
      await _expireSession(error.message);
    }
  }

  Future<void> _handleFailure(Object error) async {
    if (!mounted) return;
    if (error is NasApiError && error.isUnauthorized) {
      await _expireSession(error.message);
      return;
    }
    final message = _messageFor(error);
    state = state.copyWith(
      status: NasAccountStatus.error,
      auth: NasAuthSnapshot(
        status: NasAuthStatus.error,
        user: state.auth.user,
        expiresAt: state.auth.expiresAt,
        error: error is NasApiError ? error : null,
      ),
      errorMessage: message,
    );
  }

  Future<void> _expireSession(String message) async {
    final revision = ++_sessionRevision;
    final authService = _authService;
    if (authService != null) {
      try {
        await authService.invalidateSession();
      } catch (_) {
        // The visible state still becomes signed out; the credential service
        // will report a storage failure on the next explicit restore.
      }
    }
    if (_isCurrentSession(revision)) _setSignedOut(message);
  }

  void _setSignedOut([String? message]) {
    state = NasAccountState(
      status: NasAccountStatus.signedOut,
      auth: const NasAuthSnapshot.signedOut(),
      errorMessage: message,
    );
  }

  void _clearRuntime() {
    _sessionRevision++;
    _authService?.abandon();
    _apiClient?.close();
    _apiClient = null;
    _authService = null;
    _familyService = null;
    _configuredServerUrl = null;
  }

  @override
  void dispose() {
    _clearRuntime();
    super.dispose();
  }

  NasAccountStatus _accountStatusFor(NasAuthSnapshot auth) {
    return switch (auth.status) {
      NasAuthStatus.signedOut => NasAccountStatus.signedOut,
      NasAuthStatus.restoring => NasAccountStatus.restoring,
      NasAuthStatus.signingIn => NasAccountStatus.signingIn,
      NasAuthStatus.signingOut => NasAccountStatus.signingOut,
      NasAuthStatus.authenticated => NasAccountStatus.authenticated,
      NasAuthStatus.error => NasAccountStatus.error,
    };
  }

  String _platformName() {
    return switch (defaultTargetPlatform) {
      TargetPlatform.android => 'android',
      TargetPlatform.iOS => 'ios',
      TargetPlatform.macOS => 'macos',
      TargetPlatform.windows => 'windows',
      TargetPlatform.linux => 'linux',
      TargetPlatform.fuchsia => 'fuchsia',
    };
  }

  String _messageFor(Object error) {
    if (error is NasApiError) return error.message;
    if (error is NasCredentialsException) return error.message;
    if (error is _NasAccountException) return error.message;
    return 'NAS 操作失败，请稍后重试。';
  }
}

class _NasAccountException implements Exception {
  const _NasAccountException(this.message);

  final String message;
}
